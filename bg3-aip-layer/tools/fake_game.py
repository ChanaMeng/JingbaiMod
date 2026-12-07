"""
AIPlayer / tools/fake_game.py

假的游戏端。用途:不用启动 BG3 就能验证"手柄"和桥的协议对不对。

它会做和 Lua 模组一样的事:
  读 cmd.json  ->  改变内部状态  ->  每 200ms 写 state.json

跑自检:
    python -m tools.selftest

或者在另一个 Python 进程里手动玩:
    from tools.fake_game import FakeGame
    g = FakeGame("/tmp/bridge"); g.start()
    # 然后 Gamepad(bridge_dir="/tmp/bridge") 就能连上
"""

from __future__ import annotations

import json
import os
import threading
import time
from pathlib import Path
from typing import Any


class FakeGame(threading.Thread):
    daemon = True

    def __init__(self, bridge_dir: str | Path, tick: float = 0.1, verbose: bool = False) -> None:
        super().__init__(daemon=True)
        self.dir = Path(bridge_dir)
        self.dir.mkdir(parents=True, exist_ok=True)
        self.tick = tick
        self.verbose = verbose
        self._stop = threading.Event()
        self._cmd_seq = 0

        self.t = 0
        self.results: list[dict[str, Any]] = []
        self.macro: dict[str, Any] | None = None
        self.macro_steps = 0
        self.history: list[dict[str, Any]] = []
        self.requests: list[dict[str, Any]] = []
        self.blockers: list[dict[str, Any]] = []
        self.seq_req = 0
        self.controller = {"bound": False}
        self.pos = {"x": 10.0, "y": 0.0, "z": 20.0}
        self.counter = {"opened": 0, "picked": 0}

    # ---------------- 世界内容 ----------------
    def world(self) -> dict[str, Any]:
        return {
            "pos": self.pos,
            "degraded": False,
            "counts": {"containers": 2, "mounds": 1, "items": 3, "npcs": 1},
            "containers": [
                {"id": "c-1", "name": "木箱", "tpl": "S_TUT_Chest_A", "dist": 4.2,
                 "pos": {"x": 12.0, "y": 0.0, "z": 22.0}},
                {"id": "c-2", "name": "桶", "tpl": "S_Barrel", "dist": 9.1,
                 "pos": {"x": 15.0, "y": 0.0, "z": 25.0}},
            ],
            "mounds": [
                {"id": "m-1", "name": "土堆", "tpl": "S_DirtMound", "dist": 6.0,
                 "pos": {"x": 14.0, "y": 0.0, "z": 21.0}},
            ],
            "items": [
                {"id": "i-1", "name": "匕首", "tpl": "WPN_Dagger", "dist": 2.0,
                 "pos": {"x": 11.0, "y": 0.0, "z": 20.5}},
                {"id": "i-2", "name": "药水", "tpl": "POTION_Healing", "dist": 3.3,
                 "pos": {"x": 12.0, "y": 0.0, "z": 21.0}},
                {"id": "i-3", "name": "铲子", "tpl": "TOOL_Shovel", "dist": 5.5,
                 "pos": {"x": 13.0, "y": 0.0, "z": 20.0}},
            ],
            "npcs": [
                {"id": "n-1", "name": "地精", "tpl": "S_Goblin", "dist": 12.0,
                 "pos": {"x": 20.0, "y": 0.0, "z": 26.0}},
            ],
        }

    # ---------------- 命令处理 ----------------

    def handle(self, c: dict[str, Any]) -> None:
        op = c.get("op")
        cid = c.get("id")
        tag = c.get("tag")

        if self.verbose:
            print(f"[fake] <- {op} {c}")

        def ack(ok: bool, **kw: Any) -> None:
            self.results.append({"id": cid, "ok": ok, **kw})
            self.results = self.results[-30:]

        if op in ("heartbeat", "ping"):
            ack(True)

        elif op == "macro":
            name = c.get("name")
            args = c.get("args") or {}
            known = {"goto", "loot", "dig", "pickup", "sweep", "follow", "give",
                     "attack", "say", "come", "wait"}
            if name not in known:
                ack(False, error=f"unknown macro: {name}")
                return
            # 抢占
            if self.macro:
                self.history.append({
                    "name": self.macro["name"], "tag": self.macro.get("tag"),
                    "status": "aborted", "error": "preempted",
                    "ts": self.t * 100, "dur": 0.2,
                })
            steps = 3
            # wait 按秒数折算: 每 tick 0.1s,所以 1 秒 = 10 步
            if name == "wait":
                steps = max(1, int(float(args.get("seconds") or 3) * 10))
            # 模拟"没有铲子"
            if name == "dig" and not args.get("_has_shovel"):
                # 把铲子在背包里这件事当作前置条件,用参数控制
                pass
            self.macro = {"name": name, "tag": tag, "args": args, "active": True,
                          "startedAt": self.t}
            self.macro_steps = steps
            ack(True, macro=name, tag=tag)

        elif op == "bind":
            who = c.get("who") or "影心"
            ack(True, actor="g-2", name=who)
            self.controller = {"bound": True, "actor": "g-2", "name": who,
                               "by": "remote", "hp": 31, "maxhp": 33, "pos": self.pos}

        elif op == "where":
            ack(True, pos=self.pos, containers=self.world()["containers"][:3])

        elif op == "say":
            ack(True)

        elif op == "cancel":
            if self.macro:
                self.history.append({
                    "name": self.macro["name"], "tag": self.macro.get("tag"),
                    "status": "aborted", "error": c.get("reason") or "cancelled",
                    "ts": self.t * 100, "dur": 0.1,
                })
                self.history = self.history[-25:]
                self.macro = None
            ack(True)

        elif op == "dialog_choice":
            self.requests = [r for r in self.requests if r.get("id") != c.get("reqId")]
            ack(True, index=c.get("index"))

        else:
            ack(False, error=f"unknown op: {op}")

    # ---------------- 循环 ----------------

    def step(self) -> None:
        self.t += 1

        # 推进 macro
        if self.macro:
            self.macro_steps -= 1
            if self.macro_steps <= 0:
                name = self.macro["name"]
                self.history.append({
                    "name": name, "tag": self.macro.get("tag"),
                    "status": "done", "error": None,
                    "progress": {"items": 2} if name in ("loot", "sweep", "pickup") else {},
                    "ts": self.t * 100, "dur": 0.3,
                })
                self.history = self.history[-25:]
                if name in ("loot", "sweep"):
                    self.counter["opened"] += 1
                self.macro = None
        self.write_state()

    def write_state(self) -> None:
        st = {
            "v": 2,
            "enabled": True,
            "paused": None,
            "mode": ("macro:" + self.macro["name"]) if self.macro else "idle:idle",
            "tree": "idle:idle",
            "tick": self.t,
            "controller": self.controller,
            "macro": ({"active": True, "name": self.macro["name"],
                       "tag": self.macro.get("tag"), "status": "running",
                       "elapsed": 0.1, "progress": {}, "args": self.macro.get("args")}
                      if self.macro else
                      {"active": False, "recent": self.history[-1] if self.history else None}),
            "macroHistory": self.history[-10:],
            "macros": [{"name": n, "desc": ""} for n in
                       ("goto", "loot", "dig", "pickup", "sweep", "follow",
                        "give", "attack", "say", "come", "wait")],
            "idle": {"mode": "idle", "autoLoot": True, "followRadius": 9.0},
            "world": self.world(),
            "party": [
                {"id": "g-1", "name": "Tav", "hp": 28, "maxhp": 30, "ac": 17, "items": 6},
                {"id": "g-2", "name": "影心", "hp": 31, "maxhp": 33, "ac": 16, "items": 4},
            ],
            "combat": {"active": False, "estimate": None},
            "counters": self.counter,
            "blockers": self.blockers,
            "requests": self.requests,
            "results": self.results[-20:],
            "bindings": {},
            "notes": [],
            "cfg": {"radius": 28, "requireBrain": False},
            "log": [f"[fake] tick {self.t}"],
        }
        target = self.dir / "state.json"
        tmp = self.dir / "state.tmp"
        tmp.write_text(json.dumps(st, ensure_ascii=False), encoding="utf-8")
        os.replace(tmp, target)

    def read_cmds(self) -> None:
        f = self.dir / "cmd.json"
        try:
            st = f.stat()
        except FileNotFoundError:
            return
        key = (st.st_mtime, st.st_size)
        if getattr(self, "_last_cmd", None) == key:
            return
        self._last_cmd = key
        try:
            data = json.loads(f.read_text(encoding="utf-8"))
        except (json.JSONDecodeError, OSError):
            return
        seq = data.get("seq") or 0
        if seq <= self._cmd_seq:
            return
        self._cmd_seq = seq
        for c in data.get("cmds") or []:
            self.handle(c)

    def run(self) -> None:
        self.write_state()
        while not self._stop.is_set():
            self.read_cmds()
            self.step()
            time.sleep(self.tick)

    def stop(self) -> None:
        self._stop.set()

    # ---------------- 测试辅助 ----------------
    def push_dialog(self, options: list[str]) -> str:
        self.seq_req += 1
        rid = f"r{self.seq_req}"
        self.requests.append({"id": rid, "kind": "dialogue_choice",
                              "payload": {"options": options, "dialog": "d-1"}})
        return rid
