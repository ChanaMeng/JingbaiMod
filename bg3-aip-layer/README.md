# BG3 AI Controller

把《博德之门3》里的一个角色变成可编程的**手柄**。

它不管你怎么思考、接哪个模型、说什么话。它只负责两件事:

- **看** —— 那个角色周围有什么、血量多少、队友在哪、有什么在等答复
- **按** —— 走过去、开箱子、挖土、捡东西、攻击、跟着某人

上层接什么都可以:GPT、Claude、本地小模型、你自己写的规则引擎,
甚至一个简单的 `while` 循环。对这个项目来说都只是"有人在按键"。

---

## 为什么不是"让 AI 自动玩"

因为自动玩不好玩,而且不可控。

这里的设计是:**AI 拥有一个角色,和玩家一起玩**。

- 控制的是队伍里**非玩家操作**的那个角色,所以不抢键鼠输入,不打架
- 行为树被切成一个个**短片段**,不是一个自主循环
  玩家说"开那个箱子",就跑一个 3 秒的片段,跑完就散,不残留状态
- 没事干的时候只做一件事:跟上你。不会自己跑图刷任务

行为树存在的意义只有一个:**省掉高频长思考**。
"走到箱子、打开、拿东西、关掉"这一套不需要模型想四遍,一个 `loot` 键就够了。

---

## 三层

```
    调用方(模型 / 脚本 / 人)
              │  按一个键
              ▼
    ┌───────────────────┐
    │  Gamepad (Python) │  阻塞,等到结果才返回
    └─────────┬─────────┘
              │  cmd.json  ←→  state.json
    ┌─────────┴─────────┐
    │  Lua 控制器        │  绑定一个具体角色,不碰玩家
    ├───────────────────┤
    │  Macro 片段层      │  一次一个,跑完即销毁
    │  Idle 待命层       │  只在没片段时接管:跟随
    └───────────────────┘
              │
              ▼
         游戏引擎 (Osiris / ECS)
```

**优先级**:对话 > 战斗计划 > 战斗反射 > 当前片段 > 待命。

新指令永远抢占旧指令。玩家改主意必须立刻生效,不能等上一件事做完。

---

## 三种接入方式

### 1. Python SDK(最直接)

```python
from sdk import Gamepad

pad = Gamepad()
pad.bind()                          # 接管队伍里第一个非玩家角色
print(pad.nearby("containers"))     # 周围有什么箱子
print(pad.me())                     # 我现在控制谁、血多少

r = pad.loot()                      # 开最近的箱子,等它开完
print(r.ok, r.progress)             # True {'items': 3}

if not r:
    print(r.error)                  # 'no_shovel' / 'stuck' / 'not_found' 分得清

pad.follow()                        # 跟着玩家走(持续,直到被顶掉)
pad.sweep(radius=20)                # 把附近能处理的都处理掉
```

`press()` 是阻塞的。`pad.loot()` 返回的时候,箱子是真的开完了。
这不是为了好看 —— 如果每个动作都"发射后不管",调用方就只能写轮询,
而轮询是让 agent 变蠢最快的方式。

### 2. HTTP(任何语言)

```bash
python -m sdk.server --http 8765
```

```bash
curl localhost:8765/actions                    # 有哪些按键
curl localhost:8765/state?limit=5              # 现在的世界(裁剪过)
curl localhost:8765/nearby?kind=containers     # 周围的箱子
curl -X POST localhost:8765/act \
     -H 'Content-Type: application/json' \
     -d '{"name":"loot","args":{}}'            # 按一下,等结果
curl 'localhost:8765/events?since=0&timeout=25'  # 长轮询事件
```

### 3. MCP(Claude Desktop / Cursor 等)

```bash
pip install mcp
python -m sdk.server --mcp
```

每个按键变成一个工具。客户端里直接"让角色去开那个箱子"就行。

### 4. 命令行(调试用)

```bash
python -m sdk.cli state
python -m sdk.cli actions
python -m sdk.cli bind 影心
python -m sdk.cli press loot
python -m sdk.cli watch          # 实时看游戏里发生了什么
```

---

## 按键表

| 按键 | 作用 | 备注 |
|---|---|---|
| `bind(who)` | 接管角色 | 不传就自动挑 |
| `move_to(x, z)` | 走到坐标 | |
| `move_to_entity(id)` | 走到实体 | 箱子/土堆/物品/NPC |
| `move_to_name(name)` | 按名字走过去 | 模糊匹配最近的 |
| `loot(target)` | 开箱并全拿 | 不传就开最近的 |
| `dig(target)` | 挖土堆 | 没铲子返回 `no_shovel` |
| `pickup(target)` | 捡东西 | |
| `sweep(radius)` | **清一片区域** | 箱子土堆掉落物一次搞定 |
| `follow(who)` | 持续跟随 | 不返回"完成",只能被打断 |
| `come()` | 走到玩家身边 | |
| `attack(target)` | 接近并攻击 | |
| `give(match, to)` | 把东西给人 | 分装备 |
| `say(text)` | 游戏里说话 | 玩家在画面里看得见 |
| `stop()` | 立刻停 | |

片段列表是**游戏侧吐出来的**(`state.macros`),不是写死在 SDK 里。
Lua 里加了新片段,SDK 和 MCP 自动就有。

---

## 游戏内控制台

| 命令 | 作用 |
|---|---|
| `!aibind [名字]` | 接管角色 / 看当前接管谁 |
| `!aim [片段] [参数]` | 直接跑一个片段,如 `!aim sweep radius=15` |
| `!aimacros` | 列出所有片段 |
| `!aigo x,z` | 走到坐标 |
| `!aistop` | 取消当前片段 |
| `!aiidle on\|off` | 待命时是否顺手开箱 |
| `!aiwhere` | 周围有什么 |
| `!aistatus` | 状态 |
| `!aiprobe` | 探针(第一次装必须跑) |

---

## 安装

### 1. 装 Script Extender

唯一官方来源:[Norbyte/bg3se releases](https://github.com/Norbyte/bg3se/releases)
(下载页 assets 里的 `BG3SE-Updater-<日期>.zip`,解压只有 `DWrite.dll` 一个文件)

> 只从 GitHub 下。Nexus / 3DM / 各种整合站的版本都是二搬,而且经常落后好几个 patch。

**本机已装好**:

| 项目 | 值 |
|---|---|
| 版本 | v33(2026-10-12),内置 updater |
| 落位 | `bin\DWrite.dll`(6,429,184 字节) |
| 安装包留档 | `AIPlayer\_download\BG3SE-Updater-v33-20261012.zip` |
| 控制台开关 | `bin\ScriptExtenderSettings.json` → `CreateConsole: true` |

`DWrite.dll` 只是 5MB 的 launcher,启动时自己联网拉匹配当前游戏版本的真正扩展器。
所以 GitHub 上的版本号(launcher)和游戏里横幅显示的版本号(extender)**通常不一致**,
这是设计如此,不是装坏了。游戏打了补丁也不需要你手动更新。

判定装成功的标志:主菜单左下角出现 `BG3 Script Extender vXX` 字样,
并且 `%LOCALAPPDATA%\Larian Studios\Baldur's Gate 3\Script Extender\` 下出现当次日志。

### 2. 挂载模组

```powershell
powershell -ExecutionPolicy Bypass -File scripts\link_mod.ps1
```

用 junction 挂到 `Data\Mods`,改完不用重新打包,重开档即生效。

**本机已完成**:`Data\Mods\AIPlayer` → `AIPlayer\Mods\AIPlayer`(junction),
并且已直接写进 `PlayerProfiles\Public\modsettings.lsx` 的加载列表,
**不需要装 BG3 Mod Manager**。原文件备份在同目录 `modsettings.lsx.bak-*`。

装 BG3MM 的唯一好处是图形化开关模组;如果你之后要装别的模组,还是建议装它
(`github.com/LaughingLeader/BG3ModManager/releases`),它会把这里的改动接管过去。

### 3. 跑探针(不能跳)

进游戏载入存档,控制台敲:

```
!aiprobe
```

把生成的 `probe.json` 给我。

**为什么必须做这步**:BG3 的 Osiris 函数名没有权威文档。
`Osi.ItemToInventory` 和 `Osi.AddToInventory` 哪个存在只能实测,
对话选项的枚举接口更是。所有不确定的调用都做成了"候选表 + 首次成功即缓存",
跑完 probe 才能把真实函数名回填进 `Actuators.lua`。
现在它是**骨架 + 探测器**,不是装完就能挂机的成品。

### 4. 用

```bash
python -m sdk.cli state        # 确认连上了
python -m sdk.cli bind 影心
python -m sdk.cli press loot
```

---

## 不用游戏也能测

```bash
python -m tools.selftest
```

31 项检查,从按键到 HTTP 全跑一遍。用一个假游戏端(`tools/fake_game.py`)
模拟 state.json 的变化,不需要启动 BG3。

---

## 已知限制

**移动是天花板。** `Osi.CharacterMoveToPosition` 是"设目标点",不是走 navmesh。
被墙挡住会退化成瞬移感。所以做了卡死检测:连续 3.5 秒没位移就往侧向偏 6 米重试,
交替方向,6 次才判失败。失败会进 blocker,不是静默放弃。

**对话是最脏的一环。** 选项文本来自 UI 层,Osiris 侧能否干净枚举取决于版本。
三级兜底:Osiris 选择函数 → 按键注入(1~9) → 一律选无检定/退出项。
它不阻塞:没选项就什么都不做,睡觉时触发的剧情照常播。

**别让 AI 控玩家正在操作的角色。** 脚本和你的 WASD 会互相覆盖,表现为拉扯。
所以默认接管队伍里的非玩家角色 —— 这也是它叫"陪玩"而不是"代打"的原因。

**会写存档。** 状态改坏会留下来。第一次测试前手动备份一个。

---

## 目录

```
Mods/AIPlayer/          游戏侧的"手"
  Lua/AIPlayer/
    Core/Controller.lua   角色绑定,所有动作的唯一 actor 来源
    Core/Macro.lua        片段定义 + 运行器(实例化即销毁)
    Core/Scheduler.lua    优先级调度,200ms 一 tick
    Core/Bridge.lua       文件桥
    Skills/Verbs.lua      原子动作(不做判断,只做执行)
    Idle.lua              待命层:跟随 + 顺手
    Trees/Social.lua      对话选项
sdk/                    Python 侧
  controller.py           Gamepad —— 全部按键在这里
  server.py               HTTP + MCP
  cli.py                  命令行
tools/
  fake_game.py            假游戏端(测试用)
  selftest.py             31 项自检
scripts/                  link / unlink
```
