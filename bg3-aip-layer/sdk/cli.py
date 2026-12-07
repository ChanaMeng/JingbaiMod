"""
AIPlayer / sdk/cli.py

命令行:不写代码也能按按钮,用来验证游戏侧是不是通的。

    python -m sdk.cli state
    python -m sdk.cli actions
    python -m sdk.cli bind 影心
    python -m sdk.cli nearby containers
    python -m sdk.cli press loot
    python -m sdk.cli press goto --arg target=x,z
    python -m sdk.cli watch
"""

from __future__ import annotations

import argparse
import json
import sys
import time
from typing import Any

from .controller import Gamepad, connect


def dump(obj: Any) -> None:
    print(json.dumps(obj, ensure_ascii=False, indent=2, default=str))


def parse_args_pairs(pairs: list[str]) -> dict[str, Any]:
    """--arg k=v 转成 dict。数字自动转,含逗号的转成坐标。"""
    out: dict[str, Any] = {}
    for p in pairs:
        if "=" not in p:
            continue
        k, v = p.split("=", 1)
        if "," in v and all(x.replace(".", "").replace("-", "").isdigit() for x in v.split(",")):
            nums = [float(x) for x in v.split(",")]
            if len(nums) == 2:
                out[k] = {"kind": "pos", "x": nums[0], "y": 0, "z": nums[1]}
                continue
            if len(nums) >= 3:
                out[k] = {"kind": "pos", "x": nums[0], "y": nums[1], "z": nums[2]}
                continue
        try:
            out[k] = int(v)
        except ValueError:
            try:
                out[k] = float(v)
            except ValueError:
                out[k] = v
    return out


def main() -> None:
    ap = argparse.ArgumentParser(description="BG3 手柄 CLI")
    ap.add_argument("--bridge", default=None)
    sub = ap.add_subparsers(dest="cmd", required=True)

    sub.add_parser("state")
    sub.add_parser("me")
    sub.add_parser("actions")
    sub.add_parser("where")
    sub.add_parser("watch")

    p_near = sub.add_parser("nearby")
    p_near.add_argument("kind", nargs="?", default=None,
                        choices=[None, "containers", "mounds", "items", "npcs"])
    p_near.add_argument("--radius", type=float, default=None)

    p_bind = sub.add_parser("bind")
    p_bind.add_argument("who", nargs="?", default=None)

    p_press = sub.add_parser("press")
    p_press.add_argument("name")
    p_press.add_argument("--arg", action="append", default=[], metavar="k=v")
    p_press.add_argument("--no-wait", action="store_true")
    p_press.add_argument("--timeout", type=float, default=60)

    args = ap.parse_args()
    pad: Gamepad = connect(bridge_dir=args.bridge)

    if not pad.connected() and args.cmd not in ("state",):
        print(f"[cli] 游戏没连上。找的是: {pad.bridge.dir}", file=sys.stderr)
        print("[cli] 进游戏并载入存档后 state.json 才会出现。", file=sys.stderr)
        if args.cmd != "watch":
            return

    if args.cmd == "state":
        dump(pad.state(fresh=True))

    elif args.cmd == "me":
        dump({"connected": pad.connected(), "controller": pad.me(), "pos": pad.pos()})

    elif args.cmd == "actions":
        dump(pad.actions())

    elif args.cmd == "where":
        dump(pad.where())

    elif args.cmd == "nearby":
        dump(pad.nearby(args.kind, args.radius))

    elif args.cmd == "bind":
        r = pad.bind(args.who)
        dump({"ok": r.ok, "error": r.error, "progress": r.progress})

    elif args.cmd == "press":
        extra = parse_args_pairs(args.arg)
        r = pad.press(args.name, wait=not args.no_wait, timeout=args.timeout, **extra)
        dump({"ok": r.ok, "status": r.status, "error": r.error,
              "progress": r.progress, "elapsed": r.elapsed})

    elif args.cmd == "watch":
        print("[cli] 监听游戏事件 (Ctrl+C 退出)", file=sys.stderr)
        try:
            for ev in pad.events():
                ts = time.strftime("%H:%M:%S")
                kind = ev.get("type")
                if kind == "request":
                    print(f"{ts} [请求] {ev.get('kind')} {json.dumps(ev.get('payload'), ensure_ascii=False)}")
                elif kind == "macro":
                    print(f"{ts} [片段] {ev.get('name')} -> {ev.get('status')} {ev.get('error') or ''}")
                elif kind == "blocker":
                    print(f"{ts} [阻塞] {ev.get('code')} {ev.get('msg')}")
        except KeyboardInterrupt:
            pass


if __name__ == "__main__":
    main()
