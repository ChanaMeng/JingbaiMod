"""
AIPlayer SDK —— 把《博德之门3》里的一个角色变成可编程的"手柄"。

    from sdk import Gamepad

    pad = Gamepad()
    if pad.connected():
        pad.bind()                       # 接管队伍里第一个非玩家角色
        print(pad.nearby("containers"))  # 周围有什么箱子
        pad.loot()                       # 开最近的一个,等它开完
        pad.follow()                     # 跟着玩家走

不管上层接的是 GPT、Claude、本地小模型,还是你自己写的规则引擎,
对这里来说都只是"有人在按键"。
"""

from .controller import Bridge, Gamepad, Result, connect, find_bridge_dir

__version__ = "0.2.0"
__all__ = ["Gamepad", "Result", "Bridge", "connect", "find_bridge_dir", "__version__"]
