# JingbaiMod

写完的、没写完的 mod 都放这儿。一个 mod 一个目录，各自带 README 说清楚「做什么 / 怎么装 / 现在到哪了」。

## 目录

| 目录 | 游戏 | 说明 |
| --- | --- | --- |
| [`bg3-aip-layer/`](bg3-aip-layer/) | 博德之门3 | 把队伍里一个非玩家操作的角色变成可编程「手柄」：AI 只负责看和按，不抢键鼠；设计是「AI 拥有一个角色，和玩家一起玩」，不是自动代打。Python SDK + Lua 控制器 + Script Extender mod。 |

## 约定

- **密钥不出门**：token、API key、cookie、`.env` 一律不进库；AI 类 mod 用 `config.example.json` 当样板，真实配置放 `config.local.json`（`.gitignore` 里已挡）。
- **不进库的东西**：`__pycache__`、虚拟环境、日志、存档、第三方二进制（比如 Script Extender 的安装包）——依赖写进 README，不塞进仓库。
- **本机路径不进代码**：脚本从环境变量 / 注册表 / 相对路径取，别写死某台机器的盘符。

## 每个 mod 的读法

先看它目录里的 `README.md`。状态写在最上面（能跑 / 半成品 / 只是个想法），别让人猜。
