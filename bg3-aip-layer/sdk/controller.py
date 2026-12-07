"""
AIPlayer / sdk/controller.py

游戏手柄。

这个模块只做一件事:把《博德之门3》里一个角色暴露成"可以按的东西"。
它不知道你接的是哪个模型,也不知道你会怎么说话 —— 那些是调用方的事。

用法:

    from controller import Gamepad

    pad = Gamepad()
    pad.bind("Shadowheart")          # 接管谁(不传就自动挑一个队友)
    print(pad.nearby("containers"))  # 我周围有什么箱子
    r = pad.loot()                   # 去开最近的一个,等它开完
    print(r.ok, r.progress)          # True {'items': 3}

设计原则 —— 这几条决定了它好不好用:

1. **按键要阻塞**。`pad.loot()` 返回的时候,箱子是真的开完了。
   如果每个动作都只是"发射后不管",调用方就会写成轮询地狱,
   而轮询是让 LLM agent 变蠢最快的方式。

2. **失败要有理由**。返回 Result 而不是 bool。
   `no_shovel` / `stuck` / `not_found` 是完全不同的处境,调用方需要区分。

3. **状态和动作分离**。`state()` 永远只是读,不产生副作用。
   想动就明确按一个键。

4. **没有隐藏状态**。手柄自己不记任何东西 —— 除了一个 tag 计数器。
   所有真实状态都在游戏里,读一次拿一次。
"""

from __future__ import annotations

import itertools
import json
import os
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, Iterator


# ---------------------------------------------------------------- 桥

def find_bridge_dir() -> Path:
    """定位 Script Extender 的输出目录。"""
    candidates: list[Path] = []
    local = os.environ.get("LOCALAPPDATA")
    if local:
        candidates.append(Path(local) / "Larian Studios" / "Baldur's Gate 3" / "Script Extender" / "AIPlayer")
    home = Path.home()
    candidates.append(home / "AppData" / "Local" / "Larian Studios" / "Baldur's Gate 3" / "Script Extender" / "AIPlayer")
    candidates.append(home / "Documents" / "Larian Studios" / "Baldur's Gate 3" / "Script Extender" / "AIPlayer")
    for c in candidates:
        if c.is_dir():
            return c
    return candidates[1]


class Bridge:
    """和游戏之间唯一的数据通道:两个 JSON 文件。"""

    def __init__(self, path: Path) -> None:
        self.dir = path
        self._seq = 0
        self._state: dict[str, Any] = {}
        self._mtime = 0.0

    def read(self, force: bool = False) -> dict[str, Any]:
        f = self.dir / "state.json"
        try:
            st = f.stat()
        except FileNotFoundError:
            return {}
        if not force and st.st_mtime == self._mtime:
            return self._state
        try:
            self._state = json.loads(f.read_text(encoding="utf-8"))
            self._mtime = st.st_mtime
        except (json.JSONDecodeError, OSError):
            pass
        return self._state

    def age(self) -> float:
        try:
            return time.time() - (self.dir / "state.json").stat().st_mtime
        except FileNotFoundError:
            return 1e9

    def alive(self, max_age: float = 3.0) -> bool:
        return self.age() < max_age

    def write(self, cmds: list[dict[str, Any]]) -> list[int]:
        """写命令。返回本次分配的 id 列表,用于对回执。"""
        if not cmds:
            return []
        ids = []
        for c in cmds:
            self._seq += 1
            c["id"] = self._seq
            ids.append(self._seq)
        payload = {"seq": self._seq, "ts": time.time(), "cmds": cmds}
        tmp = self.dir / "cmd.tmp"
        target = self.dir / "cmd.json"
        for attempt in range(5):
            try:
                tmp.write_text(json.dumps(payload, ensure_ascii=False), encoding="utf-8")
                os.replace(tmp, target)
                break
            except OSError:
                # Windows 上偶尔会因为对方正在读而锁住,退一步重试
                time.sleep(0.02 * (attempt + 1))
        return ids


# ---------------------------------------------------------------- 结果

@dataclass
class Result:
    """一次按键的结果。"""

    ok: bool
    status: str = "done"       # done | failed | timeout | rejected | running
    name: str = ""
    error: str | None = None
    progress: dict[str, Any] = field(default_factory=dict)
    elapsed: float = 0.0
    tag: str | None = None

    def __bool__(self) -> bool:
        return self.ok

    def __repr__(self) -> str:
        bits = [self.status, self.name]
        if self.error:
            bits.append(f"err={self.error}")
        if self.progress:
            bits.append(str(self.progress))
        return f"<Result {' '.join(str(b) for b in bits if b)}>"

    @staticmethod
    def from_history(h: dict[str, Any]) -> "Result":
        status = h.get("status") or "failed"
        return Result(
            ok=status == "done",
            status="done" if status == "done" else (
                "timeout" if status == "timeout" else (
                    "running" if status == "running" else "failed")),
            name=h.get("name") or "",
            error=h.get("error"),
            progress=h.get("progress") or {},
            elapsed=h.get("dur") or 0.0,
            tag=h.get("tag"),
        )


# ---------------------------------------------------------------- 手柄

class Gamepad:
    """一只连接到 BG3 的手柄。

    参数:
        bridge_dir: 不传就自动找 Script Extender 的目录
        poll:       轮询间隔(秒)。0.2 已经比游戏 tick 快了,不必更小
        verbose:    打印每一次按键和回执
    """

    def __init__(
        self,
        bridge_dir: str | Path | None = None,
        poll: float = 0.2,
        verbose: bool = False,
    ) -> None:
        self.bridge = Bridge(Path(bridge_dir) if bridge_dir else find_bridge_dir())
        self.poll = poll
        self.verbose = verbose
        self._tags = itertools.count(1)
        self._seen_events: set[str] = set()

    # ---------------- 感知 ----------------

    def state(self, fresh: bool = False) -> dict[str, Any]:
        """完整快照。这是唯一的真象来源。"""
        return self.bridge.read(force=fresh)

    def connected(self) -> bool:
        return self.bridge.alive()

    def me(self) -> dict[str, Any]:
        """我控制的是谁。"""
        return self.state().get("controller") or {"bound": False}

    def pos(self) -> tuple[float, float, float] | None:
        p = (self.state().get("world") or {}).get("pos")
        if not p:
            return None
        return (p.get("x", 0.0), p.get("y", 0.0), p.get("z", 0.0))

    def party(self) -> list[dict[str, Any]]:
        return self.state().get("party") or []

    def nearby(self, kind: str | None = None, radius: float | None = None) -> Any:
        """周围有什么。

        kind: "containers" | "mounds" | "items" | "npcs" | None(全给)
        radius: 只保留这个距离内的。None 表示不限(引擎已经限制在视野内)。
        """
        if kind is not None and kind not in ("containers", "mounds", "items", "npcs"):
            raise ValueError(f"unknown kind: {kind}")
        world = self.state().get("world") or {}

        def filt(lst: list[dict[str, Any]]) -> list[dict[str, Any]]:
            if radius is None:
                return list(lst)
            return [e for e in lst if (e.get("dist") or 999) <= radius]

        if kind:
            return filt(world.get(kind) or [])
        return {k: filt(world.get(k) or []) for k in ("containers", "mounds", "items", "npcs")}

    def nearest(self, kind: str) -> dict[str, Any] | None:
        lst = self.nearby(kind)
        return lst[0] if lst else None

    def busy(self) -> bool:
        return bool((self.state().get("macro") or {}).get("active"))

    def blockers(self) -> list[dict[str, Any]]:
        return self.state().get("blockers") or []

    def requests(self) -> list[dict[str, Any]]:
        """等着处理的事(对话选项、战前评估)。"""
        return self.state().get("requests") or []

    def actions(self) -> list[dict[str, Any]]:
        """这只手柄上所有可用的按键(自描述,从游戏侧实时拉)。"""
        return self.state().get("macros") or []

    def where(self) -> dict[str, Any]:
        """问一下周围 —— 阻塞,返回引擎侧的答案。"""
        res = self.call("where", timeout=5)
        return res.get("result") or res

    # ---------------- 底层:发命令并等回执 ----------------

    def call(self, op: str, timeout: float = 5.0, **kw: Any) -> dict[str, Any]:
        """同步发一条命令,等它被受理。不追踪后续执行。"""
        cmd = {"op": op, **{k: v for k, v in kw.items() if v is not None}}
        cmd_id = self.bridge.write([cmd])[0]
        deadline = time.time() + timeout
        while time.time() < deadline:
            for r in self.state(fresh=True).get("results") or []:
                if isinstance(r, dict) and r.get("id") == cmd_id:
                    return {"ok": bool(r.get("ok")), "result": r, "id": cmd_id}
            time.sleep(self.poll)
        return {"ok": False, "error": "no receipt", "id": cmd_id}

    def raw(self, cmds: list[dict[str, Any]]) -> list[int]:
        """发原始命令。发射后不管。"""
        return self.bridge.write(cmds)

    # ---------------- 底层:按键 + 等完成 ----------------

    def press(
        self,
        name: str,
        wait: bool = True,
        timeout: float = 60.0,
        tag: str | None = None,
        **args: Any,
    ) -> Result:
        """按一个键。

        name: 片段名(goto / loot / dig / follow / attack / sweep / give / say / wait / come)
        wait: True  -> 等到这个片段结束才返回(推荐)
              False -> 返回"已启动",不等
        其余关键字参数直接作为片段参数。
        """
        tag = tag or f"t{next(self._tags)}"
        payload_args = {k: v for k, v in args.items() if v is not None}

        if self.verbose:
            print(f"[pad] press {name} {payload_args} tag={tag}")

        # "受理确认"给一个下限,否则 timeout 设得很小时会误判为被拒
        ack_timeout = max(min(timeout, 6.0), 1.5)
        ack = self.call("macro", timeout=ack_timeout, name=name, tag=tag, args=payload_args)
        if not ack.get("ok"):
            err = (ack.get("result") or {}).get("error") or ack.get("error") or "rejected"
            return Result(ok=False, status="rejected", name=name, error=str(err), tag=tag)

        if not wait:
            return Result(ok=True, status="running", name=name, tag=tag)

        started = time.time()
        deadline = started + timeout
        while time.time() < deadline:
            st = self.state(fresh=True)
            # 1) 已经完成并进了历史
            for h in st.get("macroHistory") or []:
                if isinstance(h, dict) and h.get("tag") == tag:
                    r = Result.from_history(h)
                    r.elapsed = round(time.time() - started, 1)
                    if self.verbose:
                        print(f"[pad] {name} -> {r}")
                    return r
            # 2) 还在跑: 记录进度
            cur = st.get("macro") or {}
            if cur.get("active") and cur.get("tag") == tag:
                pass
            elif cur.get("active") and cur.get("tag") != tag:
                # 被别人顶掉了(玩家/另一个 agent 下了新指令)
                return Result(ok=False, status="failed", name=name,
                              error="preempted", tag=tag,
                              elapsed=round(time.time() - started, 1))
            time.sleep(self.poll)

        return Result(ok=False, status="timeout", name=name,
                      error="wait timeout", tag=tag,
                      elapsed=round(time.time() - started, 1))

    # ---------------- 具名按键 ----------------

    def bind(self, who: str | None = None) -> Result:
        """接管一个角色。不传就自动挑队伍里第一个非玩家角色。"""
        res = self.call("bind", who=who, timeout=8)
        ok = res.get("ok")
        payload = res.get("result") or {}
        return Result(ok=bool(ok), status="done" if ok else "failed",
                      name="bind", error=None if ok else payload.get("error"),
                      progress={"actor": payload.get("actor"), "name": payload.get("name")})

    def move_to(self, x: float, z: float, y: float = 0.0,
                tol: float = 1.6, timeout: float = 90.0, wait: bool = True) -> Result:
        """走到坐标。传两个数按 (x, z) 理解 —— BG3 的 y 是高度,一般不用管。"""
        return self.press("goto", wait=wait, timeout=timeout,
                          target={"kind": "pos", "x": float(x), "y": float(y), "z": float(z)}, tol=tol)

    def move_to_entity(self, guid: str, tol: float = 1.6,
                       timeout: float = 90.0, wait: bool = True) -> Result:
        """走到某个实体(箱子/土堆/掉落物/NPC 都行)。"""
        return self.press("goto", wait=wait, timeout=timeout,
                          target={"kind": "entity", "id": guid}, tol=tol)

    def move_to_name(self, name: str, tol: float = 1.8,
                     timeout: float = 90.0, wait: bool = True) -> Result:
        """按名字找最近的走过去(容器/土堆/物品/NPC 一起匹配)。"""
        return self.press("goto", wait=wait, timeout=timeout,
                          target={"kind": "name", "name": name}, tol=tol)

    def loot(self, target: Any = None, timeout: float = 30.0, wait: bool = True) -> Result:
        """开箱子并拿走里面全部。target 不传就开最近的。"""
        return self.press("loot", wait=wait, timeout=timeout,
                          target=self._as_target(target))

    def dig(self, target: Any = None, timeout: float = 30.0, wait: bool = True) -> Result:
        """挖土堆。会先检查铲子,没有就返回 error="no_shovel"。"""
        return self.press("dig", wait=wait, timeout=timeout,
                          target=self._as_target(target))

    def pickup(self, target: Any = None, timeout: float = 20.0, wait: bool = True) -> Result:
        """捡地上的东西。"""
        return self.press("pickup", wait=wait, timeout=timeout,
                          target=self._as_target(target))

    def sweep(self, radius: float = 25.0, timeout: float = 180.0,
              wait: bool = True) -> Result:
        """把附近能处理的都处理掉: 箱子开、土堆挖、东西捡。

        这是"别让我一件件点"的那个键。适合清一片区域。
        """
        return self.press("sweep", wait=wait, timeout=timeout, radius=radius)

    def follow(self, who: str | None = None, tol: float = 3.0) -> Result:
        """持续跟随某人(默认玩家)。这是持续键,永远不返回"完成"。"""
        return self.press("follow", wait=False, target=who, tol=tol)

    def come(self, tol: float = 3.0, timeout: float = 90.0, wait: bool = True) -> Result:
        """走到玩家身边。"""
        return self.press("come", wait=wait, timeout=timeout, tol=tol)

    def attack(self, target: Any, timeout: float = 30.0, wait: bool = True) -> Result:
        """接近并攻击。"""
        return self.press("attack", wait=wait, timeout=timeout,
                          target=self._as_target(target))

    def give(self, match: str, to: str, timeout: float = 30.0) -> Result:
        """把背包里名字匹配的东西交给别人。"""
        return self.press("give", timeout=timeout, match=match, to=to)

    def say(self, text: str) -> None:
        """让角色在游戏画面里说一句话(玩家看得见)。"""
        self.raw([{"op": "say", "text": text}])

    def stop(self) -> None:
        """立刻停下当前动作。"""
        self.raw([{"op": "cancel", "reason": "stop"}])

    def wait(self, seconds: float) -> Result:
        """原地待命 N 秒。"""
        return self.press("wait", timeout=seconds + 5, seconds=seconds)

    # ---------------- 等待 ----------------

    def wait_idle(self, timeout: float = 60.0) -> bool:
        """等它把手上这摊事做完(没有片段在跑)。"""
        deadline = time.time() + timeout
        while time.time() < deadline:
            if not self.busy():
                return True
            time.sleep(self.poll)
        return False

    def wait_until(self, pred: Callable[["Gamepad"], bool],
                   timeout: float = 60.0) -> bool:
        """等某个条件成立。pred 收到 self。"""
        deadline = time.time() + timeout
        while time.time() < deadline:
            try:
                if pred(self):
                    return True
            except Exception:  # noqa: BLE001
                pass
            time.sleep(self.poll)
        return False

    # ---------------- 事件流 ----------------

    def events(self, from_now: bool = True) -> Iterator[dict[str, Any]]:
        """把游戏里发生的事吐出来: 对话选项、硬阻塞、片段完成、请求。

        from_now=True(默认)只订阅**调用之后**发生的事 —— 这才符合"订阅"的直觉。
        想连历史一起看(调试时有用),传 False。

        注意: 快照是在调用这一刻取的,不是第一次 next() 的时候。
        所以 `gen = pad.events()` 之后立刻发生的游戏事件不会被漏掉。
        """
        seen: set[str] = set(self._seen_events)
        if from_now:
            st = self.state(fresh=True)
            for req in st.get("requests") or []:
                seen.add(f"req:{req.get('id')}")
            for h in st.get("macroHistory") or []:
                if isinstance(h, dict):
                    seen.add(f"macro:{h.get('tag')}:{h.get('ts')}")
            for b in st.get("blockers") or []:
                seen.add(f"block:{b.get('code')}")

        def _gen() -> Iterator[dict[str, Any]]:
            while True:
                st = self.state(fresh=True)

                for req in st.get("requests") or []:
                    key = f"req:{req.get('id')}"
                    if key not in seen:
                        seen.add(key)
                        yield {"type": "request", **req}

                for h in st.get("macroHistory") or []:
                    if not isinstance(h, dict):
                        continue
                    key = f"macro:{h.get('tag')}:{h.get('ts')}"
                    if key not in seen:
                        seen.add(key)
                        yield {"type": "macro", **h}

                for b in st.get("blockers") or []:
                    key = f"block:{b.get('code')}"
                    if key not in seen:
                        seen.add(key)
                        yield {"type": "blocker", **b}

                time.sleep(0.2)

        return _gen()

    # ---------------- 内部 ----------------

    @staticmethod
    def _as_target(target: Any) -> Any:
        """把 target 归一化成 Lua 侧认的形式。"""
        if target is None:
            return None
        if isinstance(target, str):
            return {"kind": "entity", "id": target}
        if isinstance(target, dict):
            return target
        raise TypeError(f"unsupported target: {type(target)}")

    # ---------------- 调试 ----------------

    def __repr__(self) -> str:
        st = self.state()
        me = st.get("controller") or {}
        return (f"<Gamepad {'connected' if self.connected() else 'offline'} "
                f"actor={me.get('name') or '-'} mode={st.get('mode') or '-'}>")


def connect(**kw: Any) -> Gamepad:
    """快捷入口。等游戏连上(最多 10 秒),然后返回手柄。"""
    pad = Gamepad(**kw)
    deadline = time.time() + 10
    while time.time() < deadline:
        if pad.connected():
            return pad
        time.sleep(0.3)
    return pad
