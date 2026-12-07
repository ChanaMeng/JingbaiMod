-- AIPlayer / Core/Scheduler.lua
-- 调度层。每 200ms 一次,决定"这一帧谁在驱动 AI 的角色"。
--
-- 优先级(高 -> 低):
--   1. 对话中        -> Social 只负责"替你点选项",不碰任何移动
--   2. 战斗计划      -> 模型下发的 steps,逐条执行
--   3. 战斗反射      -> 残血喝药这类不需要思考的事
--   4. 当前 macro    -> 一次只跑一个片段,loot / dig / goto / follow ...
--   5. 待命层 Idle   -> 跟上玩家 + 顺手处理路过的东西
--
-- 关键: 第 4 层是"插槽"不是"状态机"。
-- 任何时刻来了新指令,直接顶掉正在跑的片段 —— 玩家改主意必须立刻生效。

local U = Ext.Require("AIPlayer/Core/Util.lua")
local BT = Ext.Require("AIPlayer/Core/BT.lua")
local A = Ext.Require("AIPlayer/World/Actuators.lua")
local P = Ext.Require("AIPlayer/World/Perception.lua")
local D = Ext.Require("AIPlayer/World/Dice.lua")
local Nav = Ext.Require("AIPlayer/World/Nav.lua")
local Bridge = Ext.Require("AIPlayer/Core/Bridge.lua")
local Ctrl = Ext.Require("AIPlayer/Core/Controller.lua")
local Macro = Ext.Require("AIPlayer/Core/Macro.lua")
local V = Ext.Require("AIPlayer/Skills/Verbs.lua")
local Idle = Ext.Require("AIPlayer/Idle.lua")
local Social = Ext.Require("AIPlayer/Trees/Social.lua")

local unpack = table.unpack or unpack

local S = {}

S.cfg = {
    enabled = true,
    tickMs = 200,
    radius = 28,
    requireBrain = false,       -- 默认不依赖进程外: 没接模型时 Idle 也能陪玩
    brainTimeoutMs = 15000,
    notifyCooldownMs = 60000,
    combatReflex = true,        -- 残血自动喝药
}

S.tickCount = 0
S.bb = {}
S.blacklisted = {}
S.counters = { opened = 0, dug = 0, picked = 0, moved = 0, macros = 0 }
S.blockers = {}
S.requests = {}
S.results = {}
S.requestsById = {}
S.reqSeq = 0
S.lastBrainAt = nil
S.paused = nil
S.modeName = "boot"
S.treeName = "boot"             -- 兼容旧字段
S.lastWorld = nil
S.lastParty = nil
S.lastEstimate = nil
S.goalHistory = {}

Macro.sharedBlacklist = S.blacklisted
Macro.raiseBlocker = function(code, msg) S.raiseBlocker(code, msg) end
Macro.clearBlocker = function(code) S.clearBlocker(code) end

-- ---------------- 请求 / 阻塞 ----------------

function S.request(kind, payload, ttl)
    for _, r in ipairs(S.requests) do
        if r.kind == kind and r.state == "open" then return r.id end
    end
    S.reqSeq = S.reqSeq + 1
    local id = "r" .. S.reqSeq
    local req = { id = id, kind = kind, payload = payload, ts = U.now(), state = "open",
                  ttl = ttl or 60000 }
    S.requests[#S.requests + 1] = req
    S.requestsById[id] = req
    U.log("request %s (%s)", id, kind)
    return id
end

function S.resolve(reqId, result)
    local req = S.requestsById[reqId]
    if not req then return false end
    req.state = "done"
    for i = #S.requests, 1, -1 do
        if S.requests[i].id == reqId then table.remove(S.requests, i) end
    end
    S.results[#S.results + 1] = { id = reqId, kind = req.kind, ok = true, result = result, ts = U.now() }
    while #S.results > 30 do table.remove(S.results, 1) end
    return true
end

function S.raiseBlocker(code, msg)
    local now = U.now()
    local b = S.blockers[code]
    if b and now - b.at < S.cfg.notifyCooldownMs then return end
    S.blockers[code] = { code = code, msg = msg or code, at = now, notified = false }
    U.log("blocker: %s %s", code, tostring(msg))
    -- 阻塞是"你必须知道"的少数情况之一,所以出声
    if code ~= "stuck" then
        A.notify("[AI] " .. (msg or code))
        S.blockers[code].notified = true
    end
end

function S.clearBlocker(code) S.blockers[code] = nil end

function S.blacklist(id)
    if not id then return end
    S.blacklisted[id] = U.now()
    for k, t in pairs(S.blacklisted) do
        if U.now() - t > 600000 then S.blacklisted[k] = nil end
    end
end

-- ---------------- 目标(兼容层) ----------------
-- 老接口 S.setGoal 保留,但内部已经是"起一个 goto 片段",不再有持久目标对象。
-- 这样 Init 里的 !aigo 不用改,而实现统一到 Macro 一条路上。

function S.setGoal(spec, opts)
    opts = opts or {}
    if spec and (spec.kind == "waypoint" or spec.kind == "region") then
        local ok, used = Nav.travel(spec)
        if not ok then return nil, tostring(used) end
        S.goalHistory[#S.goalHistory + 1] = { ok = true, label = tostring(spec.id), travel = used, ts = U.now() }
        return { label = tostring(spec.id), actor = Ctrl.get(), status = "arrived", travel = used }
    end
    local ok, err = Macro.start("goto", {
        target = spec, tol = opts.tol, timeout = opts.timeout or 90,
    })
    if not ok then return nil, tostring(err) end
    S.counters.macros = (S.counters.macros or 0) + 1
    local label = type(spec) == "table" and (spec.name or (spec.target and spec.target.name) or spec.id or "坐标点") or "坐标点"
    return { label = label, actor = Ctrl.get(), status = "running" }
end

function S.cancelGoal(reason)
    local ok = Macro.abort(reason or "cancelled")
    Idle.reset()
    return ok
end

-- ---------------- 控制权 ----------------

function S.setEnabled(on, reason)
    if on == S.cfg.enabled then return end
    S.cfg.enabled = on
    if on then
        S.lastBrainAt = S.lastBrainAt or U.now()
        U.log("AI control ON (%s)", tostring(reason))
        A.notify("[AI] 接管已开启")
    else
        Macro.abort("disabled")
        S.bb.plan = nil
        Idle.reset()
        U.log("AI control OFF (%s)", tostring(reason))
        A.notify("[AI] 已交还操作")
    end
end

-- ---------------- 命令 ----------------

local function applyCommand(cmd)
    local op = cmd.op
    S.lastBrainAt = U.now()

    -- 调用方给的 tag 用于把异步完成事件和这次请求对上,统一注入到 args
    if cmd.tag and type(cmd.args) == "table" then
        cmd.args.tag = cmd.args.tag or cmd.tag
    end

    if op == "heartbeat" or op == "ping" then
        return { ok = true, op = op }

    elseif op == "on" or op == "off" then
        S.setEnabled(op == "on", "remote")
        return { ok = true }

    elseif op == "notify" then
        return { ok = A.notify(tostring(cmd.text or "")) }

    elseif op == "config" and type(cmd.set) == "table" then
        for k, v in pairs(cmd.set) do S.cfg[k] = v end
        if cmd.idle and type(S.cfg) then
            for k, v in pairs(cmd.idle) do Idle.cfg[k] = v end
        end
        return { ok = true, cfg = { radius = S.cfg.radius, tickMs = S.cfg.tickMs } }

    -- ---- 主要入口: 起一个片段 ----
    elseif op == "macro" then
        local name = cmd.name
        if not name then return { ok = false, error = "macro needs name" } end
        local args = cmd.args or cmd.params or {}
        if cmd.tag then args.tag = args.tag or cmd.tag end
        local ok, err = Macro.start(name, args)
        if ok then S.counters.macros = (S.counters.macros or 0) + 1 end
        if cmd.reqId then S.resolve(cmd.reqId, { accepted = ok }) end
        return { ok = ok, error = err, macro = name, tag = cmd.tag }

    elseif op == "say" then
        return { ok = V.say(tostring(cmd.text or "")) }

    elseif op == "bind" then
        local guid, name = Ctrl.bind(cmd.who or cmd.actor or cmd.name, "remote")
        if not guid then return { ok = false, error = tostring(name) } end
        return { ok = true, actor = guid, name = name }

    elseif op == "unbind" then
        Ctrl.unbind()
        return { ok = true }

    -- ---- 兼容: 老的 goto / follow 直接映射到片段 ----
    elseif op == "goto" then
        if cmd.target and (cmd.target.kind == "waypoint" or cmd.target.kind == "region") then
            local ok, used = Nav.travel(cmd.target)
            return { ok = ok, travel = used, tag = cmd.tag }
        end
        local ok, err = Macro.start("goto", {
            target = cmd.target or {}, tol = cmd.tol, timeout = cmd.timeout or 90, tag = cmd.tag,
        })
        return { ok = ok, error = err, tag = cmd.tag }

    elseif op == "follow" then
        local id = cmd.id or (cmd.target and cmd.target.id)
        local ok, err = Macro.start("follow", { target = id, tol = cmd.tol, tag = cmd.tag })
        return { ok = ok, error = err, tag = cmd.tag }

    elseif op == "cancel" or op == "cancel_goal" or op == "stop" then
        return { ok = Macro.abort(cmd.reason or "remote") }

    elseif op == "where" then
        local w = S.lastWorld or {}
        local function pack(list, n)
            local out = {}
            for i = 1, math.min(n or 8, #(list or {})) do
                local e = list[i]
                out[i] = { id = e.id, name = e.name, tpl = e.tpl, dist = e.dist }
            end
            return out
        end
        return {
            ok = true,
            controller = Ctrl.describe(),
            pos = w.pos and { x = U.round(w.pos.x, 1), y = U.round(w.pos.y, 1), z = U.round(w.pos.z, 1) } or nil,
            containers = pack(w.containers), mounds = pack(w.mounds),
            items = pack(w.items), npcs = pack(w.npcs),
            macro = Macro.describe(),
        }

    elseif op == "query" then
        local kind = cmd.kind
        if kind == "dice" then
            return { ok = true, kind = kind, p = D.pCheck(cmd.dc or 10, cmd.mod or 0, cmd.mode) }
        elseif kind == "combat" then
            return { ok = true, kind = kind, estimate = D.combatEstimate(S.lastParty or {}, S.lastWorld and S.lastWorld.npcs or {}) }
        elseif kind == "macros" then
            return { ok = true, kind = kind, list = Macro.names() }
        end
        return { ok = false, error = "unknown query" }

    elseif op == "dialog_choice" then
        Social.choice = tonumber(cmd.index) or 1
        if cmd.reqId then S.resolve(cmd.reqId, { accepted = true, index = Social.choice }) end
        return { ok = true, index = Social.choice }

    elseif op == "plan" then
        S.bb.plan = { steps = cmd.steps or {} }
        S.bb.stepIndex = 0
        S.bb.planAt = U.now()
        if cmd.reqId then S.resolve(cmd.reqId, { accepted = true }) end
        return { ok = true, steps = #(cmd.steps or {}) }

    elseif op == "chat" then
        -- 玩家在游戏内控制台跟 AI 说话: 变成一条请求交给进程外
        local text = tostring(cmd.text or "")
        if text == "" then return { ok = false, error = "empty" } end
        local id = S.request("chat", { text = text, from = "console" })
        return { ok = true, reqId = id }

    elseif op == "clear_blacklist" then
        S.blacklisted = {}
        Macro.sharedBlacklist = S.blacklisted
        return { ok = true }
    end

    return { ok = false, error = "unknown op: " .. tostring(op) }
end

S.applyCommand = applyCommand

local function pumpCommands()
    local cmds = Bridge.pumpCommands()
    for _, c in ipairs(cmds) do
        local ok, res = pcall(applyCommand, c)
        if not ok then res = { ok = false, error = tostring(res) } end
        if c.id then res.id = c.id end
        S.results[#S.results + 1] = res
        while #S.results > 30 do table.remove(S.results, 1) end
    end
end

-- ---------------- 战斗 ----------------

-- 残血喝药。不做战术,只是别让它站着等死。
local lastRescueAt = 0
local function combatReflex()
    if not S.cfg.combatReflex then return end
    local now = U.now()
    if now - lastRescueAt < 4000 then return end
    local actor = Ctrl.get()
    if not actor then return end
    local hp, maxhp = A.hp(actor)
    if not hp or not maxhp or maxhp <= 0 then return end
    if hp / maxhp > 0.35 then return end
    local isTurn = A.isMyTurn(actor)
    if isTurn == false then return end     -- 明确不是它的回合就别瞎点
    lastRescueAt = now
    local nm = V.drinkPotion()
    if nm then U.log("reflex: 残血,喝了 %s", nm) end
end

-- 执行模型下发的战斗步骤
local function execPlan()
    local plan = S.bb.plan
    if not plan or not plan.steps or #plan.steps == 0 then return false end
    local actor = Ctrl.get()
    if not actor then return false end
    local i = (S.bb.stepIndex or 0) + 1
    local step = plan.steps[i]
    if not step then
        S.bb.plan = nil
        S.bb.stepIndex = 0
        return false
    end
    local op = step.op
    if op == "move" then
        local p = A.getPosition(actor)
        if step.pos and p and U.dist(p, step.pos) > 1.2 then
            A.moveTo(actor, step.pos)
            return true
        end
    elseif op == "spell" then
        local ok = A.useSpell(actor, step.id, step.target)
        U.log("plan spell %s -> %s", tostring(step.id), tostring(ok))
    elseif op == "attack" then
        V.attack(step.target)
    elseif op == "item" then
        A.useItem(actor, step.id, step.target)
    elseif op == "dig" then
        A.dig(actor, step.id)
    elseif op == "end" then
        A.endTurn(actor)
        S.bb.plan = nil
        S.bb.stepIndex = 0
        return false
    end
    S.bb.stepIndex = i
    return true
end

-- ---------------- 主循环 ----------------

local function isPaused()
    if not S.cfg.enabled then return "disabled" end
    if not U.firstWorking("host", { "GetHostCharacter" }) then return "no_session" end
    if Social.active then return "dialog" end
    local gs = nil
    pcall(function() gs = Ext.Utils.GetGameState() end)
    if type(gs) == "string" and not string.find(string.lower(gs), "running") then return "not_running" end
    return nil
end

local function buildCtx()
    return {
        leader = Ctrl.get(),
        world = S.lastWorld or { pos = nil, containers = {}, mounds = {}, items = {}, npcs = {} },
        party = S.lastParty or {},
        enemies = S.lastWorld and S.lastWorld.npcs or {},
        estimate = S.lastEstimate,
        bb = S.bb,
        blacklisted = S.blacklisted,
        counters = S.counters,
        log = function(m) U.log("%s", m) end,
        request = function(kind, payload) return S.request(kind, payload) end,
        raiseBlocker = function(code, msg) S.raiseBlocker(code, msg) end,
        clearBlocker = function(code) S.clearBlocker(code) end,
        blacklist = function(id) S.blacklist(id) end,
        moveTo = function(pos)
            local a = Ctrl.get()
            if a then A.moveTo(a, pos) end
        end,
    }
end

function S.tick()
    S.tickCount = S.tickCount + 1
    pcall(pumpCommands)

    if S.cfg.requireBrain and S.cfg.enabled and S.lastBrainAt
        and U.now() - S.lastBrainAt > S.cfg.brainTimeoutMs then
        S.setEnabled(false, "brain offline")
        return
    end

    local paused = isPaused()
    S.paused = paused

    -- ---- 世界快照 ----
    if paused ~= "no_session" then
        local actor = Ctrl.get()
        Ctrl.world = S.lastWorld
        if S.tickCount % 2 == 0 or not S.lastWorld then
            local ok, w = pcall(P.snapshot, S.tickCount, actor)
            if ok then
                S.lastWorld = w
                Ctrl.setWorld(w)
            end
        end
        if S.tickCount % 5 == 0 then
            local ok, p = pcall(P.partyState)
            if ok then S.lastParty = p end
            local inCombat = A.inCombat()
            S.lastInCombat = inCombat
            if inCombat then
                local okE, est = pcall(D.combatEstimate, S.lastParty or {}, S.lastWorld and S.lastWorld.npcs or {})
                if okE then S.lastEstimate = est end
            else
                S.lastEstimate = nil
            end
        end
    end

    -- ---- 驱动 ----
    if paused then
        -- 对话中只让 Social 处理选项,不碰移动。
        -- 注意: 这里不 abort macro,恢复后它自己继续 —— 玩家睡觉触发的剧情不会打断已经排好的事。
        if paused == "dialog" then
            pcall(BT.tick, Social.tree, buildCtx())
        end
        S.modeName = paused
    else
        local inCombat = A.inCombat()
        if inCombat then combatReflex() end

        if inCombat and execPlan() then
            S.modeName = "plan"
        else
            local st = Macro.step()
            if st then
                local cur = Macro.current
                S.modeName = "macro:" .. tostring(cur and cur.name or st)
            else
                Idle.tick({ inCombat = inCombat })
                S.modeName = "idle:" .. tostring(Idle.mode)
            end
        end
    end
    S.treeName = S.modeName

    if S.tickCount % 2 == 0 then pcall(S.writeState) end
end

-- ---------------- 状态回写 ----------------

function S.writeState()
    local blockers = {}
    for _, b in pairs(S.blockers) do blockers[#blockers + 1] = { code = b.code, msg = b.msg } end

    local reqs = {}
    for _, r in ipairs(S.requests) do
        reqs[#reqs + 1] = { id = r.id, kind = r.kind, payload = r.payload }
        if U.now() - r.ts > r.ttl then r.state = "expired" end
    end

    local logTail = {}
    for i = math.max(1, #U.logs - 39), #U.logs do logTail[#logTail + 1] = U.logs[i] end

    local world = nil
    if S.lastWorld then
        world = {
            pos = S.lastWorld.pos,
            counts = S.lastWorld.counts,
            degraded = S.lastWorld.degraded,
            containers = S.lastWorld.containers,
            mounds = S.lastWorld.mounds,
            items = S.lastWorld.items,
            npcs = S.lastWorld.npcs,
        }
    end

    Bridge.writeState({
        v = 2,
        enabled = S.cfg.enabled,
        paused = S.paused,
        mode = S.modeName,
        tree = S.modeName,                       -- 兼容
        tick = S.tickCount,
        controller = Ctrl.describe(),
        macro = Macro.describe(),
        macroHistory = { unpack(Macro.history) },
        macros = Macro.names(),
        idle = Idle.describe(),
        world = world,
        party = S.lastParty,
        combat = { active = A.inCombat(), estimate = S.lastEstimate },
        goalHistory = { unpack(S.goalHistory) },
        counters = S.counters,
        blockers = blockers,
        requests = reqs,
        results = S.results,
        bindings = A.bindingsSummary(),
        notes = A.notes(),
        cfg = { radius = S.cfg.radius, requireBrain = S.cfg.requireBrain },
        log = logTail,
    })
end

S.Social = Social
S.Macro = Macro
S.Ctrl = Ctrl
S.Idle = Idle

return S
