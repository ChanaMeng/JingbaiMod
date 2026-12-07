-- AIPlayer / Idle.lua
-- 待命层。没有 macro 在跑时,这里决定 AI 做什么。
--
-- 关键立场: 待命层**不是**"自主探索 AI"。
-- 它是一个陪玩角色在没事时的自然行为 —— 跟上你、顺手处理路过的东西、站着等。
-- 如果它自己跑图、自己开箱、自己刷任务,那就变成"你看它玩"了,不是"它陪你玩"。
--
-- 所以这里的规则刻意保守:
--   * 离玩家超过 followRadius 就跟上(唯一无条件行为)
--   * 玩家不动的时候不主动做事(聊天、看剧情、翻背包时不该有角色在乱跑)
--   * 顺手开箱只在玩家移动时、且目标很近时发生
--   * 战斗交给战斗层,这里不插手
--
-- autoLoot 可以关掉(!aiidle off),关了之后 AI 只跟随,完全听指令。

local U = Ext.Require("AIPlayer/Core/Util.lua")
local A = Ext.Require("AIPlayer/World/Actuators.lua")
local Ctrl = Ext.Require("AIPlayer/Core/Controller.lua")
local V = Ext.Require("AIPlayer/Skills/Verbs.lua")
local Macro = Ext.Require("AIPlayer/Core/Macro.lua")

local I = {}

I.cfg = {
    followRadius = 9.0,     -- 超过这个距离就追
    catchupTol = 5.5,       -- 追到多近算跟上
    autoLoot = true,        -- 是否顺手开箱
    lootRadius = 7.0,       -- 顺手开箱的最大距离
    lootIntervalMs = 2500,  -- 检查间隔,别每 tick 都扫
    playerMovingDist = 1.0, -- 玩家位移超过这个值才算"在走"
}

I.lastLootCheck = 0
I.lastPlayerPos = nil
I.mode = "idle"             -- idle | follow | loot

function I.reset()
    I.lastLootCheck = 0
    I.lastPlayerPos = nil
    I.mode = "idle"
end

-- 玩家是不是在走。站着不动时不主动做事。
local function playerMoving()
    local pid = V.player()
    if not pid then return false end
    local p = A.getPosition(pid)
    if not p then return false end
    local moved = false
    if I.lastPlayerPos then
        moved = U.dist(p, I.lastPlayerPos) > I.cfg.playerMovingDist
    end
    I.lastPlayerPos = p
    return moved
end

-- 附近的、值得顺手处理的东西
local function nearbyLoot(origin)
    local function near(e)
        return e.pos and U.dist(origin, e.pos) <= I.cfg.lootRadius
    end
    local c = V.nearest("containers", near)
    if c then return "loot", c end
    local it = V.nearest("items", near)
    if it then return "pickup", it end
    return nil
end

-- 返回当前状态字符串,给 state.json 用
function I.tick(ctx)
    if Macro.busy() then I.mode = "macro"; return I.mode end
    if not Ctrl.get() then I.mode = "unbound"; return I.mode end

    -- 战斗中不抢动作(战斗有自己的层)
    if ctx and ctx.inCombat then I.mode = "combat"; return I.mode end

    local pid = V.player()
    if not pid then
        -- 单人退化模式: AI 控的就是玩家自己,没有"跟随"的概念
        I.mode = "solo"
        return I.mode
    end

    local me, them = V.pos(), A.getPosition(pid)
    if not me or not them then I.mode = "idle"; return I.mode end

    local d = U.dist(me, them)

    -- 1. 掉队了,追上去。这条无条件优先。
    if d > I.cfg.followRadius then
        local ok = Macro.start("follow", { target = pid, tol = I.cfg.catchupTol })
        I.mode = ok and "follow" or "idle"
        return I.mode
    end

    -- 2. 顺手处理路过的东西。只在玩家移动时做。
    if I.cfg.autoLoot and playerMoving() then
        local now = U.now()
        if now - I.lastLootCheck > I.cfg.lootIntervalMs then
            I.lastLootCheck = now
            local kind, target = nearbyLoot(me)
            if kind then
                local ok = Macro.start(kind, { target = target.id })
                if ok then
                    I.mode = kind
                    U.log("idle: 顺手 %s %s", kind, tostring(target.name or target.id))
                    return I.mode
                end
            end
        end
    end

    I.mode = "idle"
    return I.mode
end

function I.describe()
    return { mode = I.mode, autoLoot = I.cfg.autoLoot, followRadius = I.cfg.followRadius }
end

return I
