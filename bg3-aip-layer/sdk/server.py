"""
AIPlayer / sdk/server.py

把手柄暴露出去。两种协议,同一只 Gamepad:

  HTTP  —— 任何语言、任何 agent 框架都能接。最通用的形态。
  MCP   —— Claude Desktop / Cursor / 一堆现成客户端可以直接挂成工具。
           需要 `pip install mcp`,没装就只跑 HTTP。

HTTP:
    python -m sdk.server --http 8765

    GET  /health                 连接状态
    GET  /state                  完整快照
    GET  /actions                有哪些按键(自描述)
    GET  /nearby?kind=containers&radius=10
    POST /act                    {"name":"loot","args":{},"wait":true,"timeout":30}
    GET  /events?since=<ts>      增量事件(对话选项/阻塞/片段完成)

MCP:
    python -m sdk.server --mcp
"""

from __future__ import annotations

import argparse
import json
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any
from urllib.parse import parse_qs, urlparse

from .controller import Gamepad, connect


# ---------------------------------------------------------------- HTTP

def make_handler(pad: Gamepad) -> type[BaseHTTPRequestHandler]:
    class Handler(BaseHTTPRequestHandler):
        server_version = "AIPlayer/0.2"

        def log_message(self, fmt: str, *args: Any) -> None:  # 安静点
            if os_debug():
                sys.stderr.write("[http] " + (fmt % args) + "\n")

        # ---- 工具 ----
        def _json(self, obj: Any, code: int = 200) -> None:
            body = json.dumps(obj, ensure_ascii=False, default=str).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Access-Control-Allow-Origin", "*")
            self.end_headers()
            self.wfile.write(body)

        def _body(self) -> dict[str, Any]:
            try:
                n = int(self.headers.get("Content-Length") or 0)
                raw = self.rfile.read(n) if n else b"{}"
                data = json.loads(raw.decode("utf-8") or "{}")
                return data if isinstance(data, dict) else {}
            except (ValueError, json.JSONDecodeError):
                return {}

        # ---- 路由 ----
        def do_OPTIONS(self) -> None:  # noqa: N802
            self.send_response(204)
            self.send_header("Access-Control-Allow-Origin", "*")
            self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
            self.send_header("Access-Control-Allow-Headers", "Content-Type")
            self.end_headers()

        def do_GET(self) -> None:  # noqa: N802
            u = urlparse(self.path)
            q = parse_qs(u.query)
            path = u.path.rstrip("/") or "/"

            try:
                if path in ("/", "/health"):
                    self._json({
                        "ok": True,
                        "connected": pad.connected(),
                        "age": round(pad.bridge.age(), 2),
                        "controller": pad.me(),
                        "mode": pad.state().get("mode"),
                    })

                elif path == "/state":
                    st = pad.state(fresh=True)
                    # world 里的列表可能很长,默认只给最近的 12 个
                    limit = int((q.get("limit") or ["12"])[0])
                    world = st.get("world") or {}
                    st = dict(st)
                    st["world"] = {
                        **world,
                        **{k: (world.get(k) or [])[:limit]
                           for k in ("containers", "mounds", "items", "npcs")},
                    }
                    self._json(st)

                elif path == "/actions":
                    self._json({"ok": True, "actions": pad.actions()})

                elif path == "/nearby":
                    kind = (q.get("kind") or [None])[0]
                    radius = q.get("radius")
                    self._json({
                        "ok": True,
                        "pos": pad.pos(),
                        "items": pad.nearby(kind, float(radius[0]) if radius else None),
                    })

                elif path == "/events":
                    since = float((q.get("since") or ["0"])[0])
                    timeout = min(float((q.get("timeout") or ["20"])[0]), 60)
                    self._json({"ok": True, "events": collect_events(pad, since, timeout)})

                else:
                    self._json({"ok": False, "error": "not found"}, 404)

            except Exception as exc:  # noqa: BLE001
                self._json({"ok": False, "error": str(exc)}, 500)

        def do_POST(self) -> None:  # noqa: N802
            u = urlparse(self.path)
            path = u.path.rstrip("/")

            if path != "/act":
                self._json({"ok": False, "error": "not found"}, 404)
                return

            body = self._body()
            name = body.get("name")
            if not name:
                self._json({"ok": False, "error": "missing name"}, 400)
                return

            args = body.get("args") or {}
            wait = bool(body.get("wait", True))
            timeout = float(body.get("timeout", 60))

            try:
                r = pad.press(str(name), wait=wait, timeout=timeout, **args)
                self._json({
                    "ok": r.ok, "status": r.status, "name": r.name,
                    "error": r.error, "progress": r.progress,
                    "elapsed": r.elapsed, "tag": r.tag,
                })
            except TypeError as exc:
                self._json({"ok": False, "error": f"bad args: {exc}"}, 400)
            except Exception as exc:  # noqa: BLE001
                self._json({"ok": False, "error": str(exc)}, 500)

    return Handler


def os_debug() -> bool:
    import os
    return os.environ.get("AIPLAYER_DEBUG") == "1"


def collect_events(pad: Gamepad, since: float, timeout: float) -> list[dict[str, Any]]:
    """长轮询: 等到有事件或超时。"""
    deadline = time.time() + timeout
    base = since or time.time()
    while True:
        st = pad.state(fresh=True)
        out: list[dict[str, Any]] = []

        for req in st.get("requests") or []:
            out.append({"type": "request", "ts": base, **req})

        for h in st.get("macroHistory") or []:
            if isinstance(h, dict) and (h.get("ts") or 0) > since:
                out.append({"type": "macro", **h})

        for b in st.get("blockers") or []:
            out.append({"type": "blocker", **b, "ts": base})

        if out or time.time() >= deadline:
            return out
        time.sleep(0.25)


def serve_http(port: int, bridge: str | None = None) -> None:
    pad = connect(bridge_dir=bridge)
    httpd = ThreadingHTTPServer(("127.0.0.1", port), make_handler(pad))
    print(f"[aip] gamepad -> {pad.bridge.dir}")
    print(f"[aip] http://127.0.0.1:{port}  (GET /actions 看有哪些按键)")
    if not pad.connected():
        print("[aip] 游戏还没连上 —— 进存档后 state.json 才会出现", file=sys.stderr)
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        print("\n[aip] bye")


# ---------------------------------------------------------------- MCP

def serve_mcp(bridge: str | None = None) -> None:
    try:
        from mcp.server.fastmcp import FastMCP
    except ImportError:
        print("[aip] 没装 mcp: pip install mcp", file=sys.stderr)
        sys.exit(1)

    pad = connect(bridge_dir=bridge)
    mcp = FastMCP("bg3-controller")

    def _r(r) -> dict[str, Any]:
        return {"ok": r.ok, "status": r.status, "error": r.error,
                "progress": r.progress, "elapsed": r.elapsed}

    @mcp.tool()
    def observe() -> dict[str, Any]:
        """看: 我在哪、控制谁、周围有什么、队友状态、有什么在等我处理。"""
        st = pad.state(fresh=True)
        world = st.get("world") or {}
        return {
            "me": st.get("controller"),
            "mode": st.get("mode"),
            "pos": pad.pos(),
            "party": st.get("party"),
            "combat": st.get("combat"),
            "blockers": st.get("blockers"),
            "requests": st.get("requests"),
            "nearby": {k: (world.get(k) or [])[:10]
                       for k in ("containers", "mounds", "items", "npcs")},
        }

    @mcp.tool()
    def press(name: str, args: dict[str, Any] | None = None, timeout: float = 60) -> dict[str, Any]:
        """按任意一个键。name 见 /actions,args 是该片段的参数。等它做完才返回。"""
        return _r(pad.press(name, timeout=timeout, **(args or {})))

    @mcp.tool()
    def move_to(x: float, z: float, tol: float = 1.6) -> dict[str, Any]:
        """走到地图坐标 (x, z)。"""
        return _r(pad.move_to(x, z, tol=tol))

    @mcp.tool()
    def move_to_entity(guid: str, tol: float = 1.6) -> dict[str, Any]:
        """走到某个实体(箱子/土堆/物品/NPC),guid 从 observe 里拿。"""
        return _r(pad.move_to_entity(guid, tol=tol))

    @mcp.tool()
    def loot(guid: str | None = None) -> dict[str, Any]:
        """开箱子拿东西。不给 guid 就开最近的一个。"""
        return _r(pad.loot(guid))

    @mcp.tool()
    def dig(guid: str | None = None) -> dict[str, Any]:
        """挖土堆。没有铲子会返回 error=no_shovel。"""
        return _r(pad.dig(guid))

    @mcp.tool()
    def pickup(guid: str | None = None) -> dict[str, Any]:
        """捡地上的东西。"""
        return _r(pad.pickup(guid))

    @mcp.tool()
    def sweep(radius: float = 25.0) -> dict[str, Any]:
        """清一片区域: 箱子开、土堆挖、东西捡,直到没有可做的。"""
        return _r(pad.sweep(radius))

    @mcp.tool()
    def follow(tol: float = 3.0) -> dict[str, Any]:
        """持续跟随玩家。"""
        return _r(pad.follow(tol=tol))

    @mcp.tool()
    def come() -> dict[str, Any]:
        """走到玩家身边。"""
        return _r(pad.come())

    @mcp.tool()
    def attack(guid: str) -> dict[str, Any]:
        """接近并攻击目标。"""
        return _r(pad.attack(guid))

    @mcp.tool()
    def give(match: str, to: str) -> dict[str, Any]:
        """把背包里名字含 match 的东西交给 to(角色名)。"""
        return _r(pad.give(match, to))

    @mcp.tool()
    def say(text: str) -> dict[str, Any]:
        """在游戏画面里说一句话。"""
        pad.say(text)
        return {"ok": True}

    @mcp.tool()
    def stop() -> dict[str, Any]:
        """立刻停下当前动作。"""
        pad.stop()
        return {"ok": True}

    @mcp.tool()
    def bind(who: str | None = None) -> dict[str, Any]:
        """接管一个角色。不传就自动挑队伍里第一个非玩家角色。"""
        return _r(pad.bind(who))

    @mcp.tool()
    def choose_dialog(index: int) -> dict[str, Any]:
        """处理正在进行的对话选项(从 observe 的 requests 里拿 reqId 和选项)。"""
        reqs = [r for r in pad.requests() if r.get("kind") == "dialogue_choice"]
        if not reqs:
            return {"ok": False, "error": "no active dialogue request"}
        pad.raw([{"op": "dialog_choice", "index": index, "reqId": reqs[0].get("id")}])
        return {"ok": True, "index": index}

    print(f"[aip] MCP server on stdio, bridge={pad.bridge.dir}", file=sys.stderr)
    mcp.run()


# ---------------------------------------------------------------- 入口

def main() -> None:
    ap = argparse.ArgumentParser(description="BG3 AI Controller")
    ap.add_argument("--http", type=int, nargs="?", const=8765,
                    help="跑 HTTP 服务(默认端口 8765)")
    ap.add_argument("--mcp", action="store_true", help="跑 MCP 服务(stdio)")
    ap.add_argument("--bridge", default=None, help="指定 state.json 目录")
    args = ap.parse_args()

    if args.mcp:
        serve_mcp(args.bridge)
    elif args.http:
        serve_http(args.http, args.bridge)
    else:
        ap.print_help()


if __name__ == "__main__":
    main()
