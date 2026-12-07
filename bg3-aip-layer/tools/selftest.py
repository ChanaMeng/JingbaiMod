"""
AIPlayer / tools/selftest.py

不用启动游戏,把整条控制链路跑一遍:
    手柄按键 -> cmd.json -> 假游戏 -> state.json -> 手柄拿到结果

    python -m tools.selftest
"""

from __future__ import annotations

import sys
import tempfile
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from sdk.controller import Gamepad          # noqa: E402
from tools.fake_game import FakeGame        # noqa: E402

PASS, FAIL = 0, 0


def check(label: str, cond: bool, detail: str = "") -> None:
    global PASS, FAIL
    if cond:
        PASS += 1
        print(f"  ok   {label}")
    else:
        FAIL += 1
        print(f"  FAIL {label}  {detail}")


def main() -> int:
    d = Path(tempfile.mkdtemp(prefix="aip_"))
    game = FakeGame(d)
    game.start()
    time.sleep(0.3)

    pad = Gamepad(bridge_dir=d, poll=0.05)
    print(f"bridge: {d}")

    print("\n[连接与感知]")
    check("connected", pad.connected())
    check("有世界快照", pad.state().get("world") is not None)
    check("pos 可读", pad.pos() is not None, str(pad.pos()))
    check("nearby 有容器", len(pad.nearby("containers")) == 2)
    check("nearby 带半径过滤", len(pad.nearby("containers", radius=5)) == 1)
    check("actions 自描述", any(a["name"] == "loot" for a in pad.actions()))

    print("\n[绑定]")
    r = pad.bind("影心")
    check("bind 成功", r.ok, str(r))
    check("me 返回被控角色", pad.me().get("name") == "影心", str(pad.me()))

    print("\n[同步查询]")
    w = pad.where()
    check("where 返回位置", isinstance(w, dict) and w.get("pos") is not None, str(w))

    print("\n[按键: 阻塞到完成]")
    t0 = time.time()
    r = pad.loot("c-1")
    dt = time.time() - t0
    check("loot ok", r.ok, str(r))
    check("loot 拿到进度", r.progress.get("items") == 2, str(r.progress))
    check("loot 确实等了一会儿", 0.2 <= dt <= 5, f"{dt:.2f}s")
    check("结束后不再 busy", not pad.busy())

    print("\n[按键: 不等待]")
    r = pad.press("sweep", wait=False, radius=20)
    check("sweep 已启动", r.ok and r.status == "running", str(r))
    time.sleep(0.1)
    check("启动后 busy", pad.busy())
    check("wait_idle 能等到结束", pad.wait_idle(timeout=8))

    print("\n[按键: 被拒绝]")
    r = pad.press("teleport_moon", wait=False)
    check("未知片段被拒", (not r.ok) and r.status == "rejected", str(r))

    print("\n[抢占]")
    r1 = pad.press("follow", wait=False)
    time.sleep(0.05)
    r2 = pad.press("loot", wait=True, timeout=8)
    check("后一个片段能顶掉前一个", r2.ok, str(r2))

    print("\n[取消]")
    pad.follow()
    time.sleep(0.1)
    pad.stop()
    time.sleep(0.3)
    check("stop 之后空闲", not pad.busy())

    print("\n[事件流]")
    gen = pad.events()                 # 先订阅,再让游戏发生事
    game.push_dialog(["打他", "说服他", "走开"])
    ev = next(gen, None)
    check("能收到对话请求事件", ev is not None and ev.get("type") == "request", str(ev))
    if ev:
        check("事件里有选项", len((ev.get("payload") or {}).get("options") or []) == 3)

    print("\n[对话选项]")
    time.sleep(0.3)                    # 等 state.json 落盘
    reqs = [r for r in pad.requests() if r.get("kind") == "dialogue_choice"]
    check("requests 里能看到对话", len(reqs) == 1, str(reqs))
    if reqs:
        ack = pad.call("dialog_choice", index=2, reqId=reqs[0]["id"])
        check("选项已下发", ack.get("ok"), str(ack))
        time.sleep(0.4)
        check("处理完请求消失", len(pad.requests()) == 0, str(pad.requests()))

    print("\n[超时路径]")
    r = pad.press("wait", timeout=0.4, seconds=3, wait=True)
    check("超时返回 timeout", r.status == "timeout", str(r))

    print("\n[HTTP 入口]")
    test_http(pad)

    game.stop()
    print(f"\n{PASS} passed, {FAIL} failed")
    return 0 if FAIL == 0 else 1


def test_http(pad: Gamepad) -> None:
    import json as _json
    import threading
    import urllib.request
    from http.server import ThreadingHTTPServer

    from sdk.server import make_handler

    srv = ThreadingHTTPServer(("127.0.0.1", 0), make_handler(pad))
    port = srv.server_address[1]
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{port}"

    def get(path: str) -> dict:
        with urllib.request.urlopen(base + path, timeout=10) as resp:
            return _json.loads(resp.read().decode("utf-8"))

    def post(path: str, body: dict) -> dict:
        req = urllib.request.Request(
            base + path, data=_json.dumps(body).encode("utf-8"),
            headers={"Content-Type": "application/json"}, method="POST")
        with urllib.request.urlopen(req, timeout=30) as resp:
            return _json.loads(resp.read().decode("utf-8"))

    try:
        h = get("/health")
        check("GET /health", h.get("ok") is True, str(h))

        a = get("/actions")
        check("GET /actions 自描述", any(x["name"] == "loot" for x in a.get("actions") or []))

        s = get("/state?limit=3")
        check("GET /state 裁剪列表", len((s.get("world") or {}).get("containers") or []) <= 3)

        r = post("/act", {"name": "loot", "args": {"target": {"kind": "entity", "id": "c-1"}}})
        check("POST /act 阻塞到完成", r.get("ok") is True and r.get("status") == "done", str(r))

        r2 = post("/act", {"name": "nope", "args": {}})
        check("POST /act 拒绝未知片段", r2.get("ok") is False, str(r2))

        n = get("/nearby?kind=items&radius=3")
        check("GET /nearby 过滤", len(n.get("items") or []) >= 1, str(n))
    finally:
        srv.shutdown()


if __name__ == "__main__":
    sys.exit(main())
