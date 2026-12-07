-- AIPlayer / Core/Macro.lua
-- 片段式行为树。
--
-- 这是整个设计里最重要的一层,也是和"传统行为树 AI"最大的区别:
--
--   传统做法: 写一棵大树,每 tick 从根往下走,隐式状态活在树的游标里。
--             结果是 AI 被锁在一条自主循环里,玩家的意图插不进去。
--
--   这里的做法: 每个 macro 是一个**短片段**,只在被调用时构建一次(全新实例),
--             跑完即销毁。所有中间状态都在 build 时创建的闭包里,
--             实例没了状态就没了 —— 不存在"上一个动作的残留"污染下一个动作。
--
-- 于是:
--   * 模型/玩家说"去开那个箱子" -> 起一个 loot 实例,三秒后自己消失
--   * 说"跟上我"               -> 起一个 follow 实例,一直跑到被打断
--   * 什么都不说               -> 没有实例,角色待命(Idle 层接管)
--
-- 一次只有一个 macro 在跑(互斥)。新 macro 默认抢占旧的 ——
-- 玩家随时改主意,AI 必须立刻转向,不能被上一件事卡住。

local U = Ext.Require("AIPlayer/Core/Util.lua")
local BT = Ext.Require("AIPlayer/Core/BT.lua")
local A = Ext.Require("AIPlayer/World/Actuators.lua")
local Nav = Ext.Require("AIPlayer/World/Nav.lua")
local Ctrl = Ext.Require("AIPlayer/Core/Controller.lua")
local V = Ext.Require("AIPlayer/Skills/Verbs.lua")

local M = {}

M.current = nil
M.history = {}

-- ---------------- 片段内的小工具 ----------------

-- 走到某个动态位置。pos 每 tick 重新取,所以可以跟会动的目标。
-- 关键: g 是 build 时创建的闭包局部 —— 实例销毁,状态就没了。
local function navTo(label, getPos, tol, timeoutSec)
    local g = nil
    return BT.action("nav:" .. label, function(ctx)
        local pos = getPos(ctx)
        if not pos then return false end
        if not g then
            local actor = V.actor()
            if not actor then return false end
            g = {
                actor = actor, pos = pos, tol = tol or 1.6, label = label,
                status = "running", retries = 0,
                deadline = timeoutSec and (U.now() + timeoutSec * 1000) or nil,
            }
        end
        g.pos = pos
        local st, reason = Nav.step(g)
        if st == "arrived" then
            ctx.progress.dist = g.dist and U.round(g.dist, 1) or 0
            return true
        end
        if st == "failed" then
            ctx.lastError = label .. ": " .. tostring(reason)
            return false
        end
        ctx.progress.dist = g.dist and U.round(g.dist, 1) or nil
        return BT.RUNNING
    end)
end

-- 目标解析: 允许传 {kind="entity"/"pos"/"name", ...},也允许直接传 guid 字符串
local function resolvePos(spec)
    if type(spec) == "string" then return A.getPosition(spec) end
    if type(spec) ~= "table" then return nil end
    if spec.kind == "pos" or (spec.x and spec.z) then
        return U.v(spec.x, spec.y or 0, spec.z)
    end
    if spec.pos then return spec.pos end
    if spec.id then return A.getPosition(spec.id) end
    if spec.name then
        local hit = V.nearest("containers", function(e)
            return U.contains(tostring(e.name or "") .. " " .. tostring(e.tpl or ""), spec.name)
        end)
        if not hit then
            hit = V.nearest("mounds", function(e)
                return U.contains(tostring(e.name or "") .. " " .. tostring(e.tpl or ""), spec.name)
            end)
        end
        if not hit then
            hit = V.nearest("items", function(e)
                return U.contains(tostring(e.name or "") .. " " .. tostring(e.tpl or ""), spec.name)
            end)
        end
        return hit and hit.pos or nil
    end
    return nil
end

local function resolveEntity(spec)
    if type(spec) == "string" then return spec end
    if type(spec) ~= "table" then return nil end
    if spec.id then return spec.id end
    return nil
end

-- ---------------- 片段定义 ----------------
-- 每个 def 是 { build = function(args) -> BT node, desc = "...", persist = bool }
--   persist = true 表示"持续态"(follow),不会自己结束,只能被打断或取消。

local DEFS = {}

-- 走到某处。最基础的片段,其他片段内部都用它。
-- 注意: goto 是 Lua 保留字,字段名必须写成 ["goto"]
DEFS["goto"] = {
    desc = "走到坐标 / 实体 / 名字匹配的最近目标",
    build = function(args)
        local target = args.target or args
        return navTo("goto", function() return resolvePos(target) end, args.tol or 1.6, args.timeout or 60)
    end,
}

-- 开容器并全拿
DEFS.loot = {
    desc = "走到容器 -> 打开 -> 拿走全部内容",
    build = function(args)
        local id = resolveEntity(args.target or args)
        local picked = { id = nil }
        return BT.sequence("loot", {
            BT.action("pick", function(ctx)
                if id then picked.id = id; return true end
                local c = V.nearest("containers", nil, ctx.blacklisted)
                if not c then return false end
                picked.id, picked.pos = c.id, c.pos
                return true
            end),
            navTo("toChest", function()
                if picked.pos then return picked.pos end
                return picked.id and A.getPosition(picked.id) or nil
            end, 2.2, 14),
            BT.action("open", function(ctx)
                local ok, err = V.open(picked.id)
                if not ok then
                    ctx.blacklist(picked.id)
                    ctx.lastError = "open failed: " .. tostring(err)
                    return false
                end
                ctx.counters.opened = (ctx.counters.opened or 0) + 1
                return true
            end),
            BT.wait("settle", 0.45),
            BT.action("takeAll", function(ctx)
                local n = V.takeAll(picked.id, picked.pos, 3.0)
                ctx.counters.picked = (ctx.counters.picked or 0) + n
                ctx.progress.items = n
                ctx.blacklist(picked.id)
                return true
            end),
        })
    end,
}

-- 挖土堆
DEFS.dig = {
    desc = "走到土堆 -> 挖开(需要铲子,没有会报 no_shovel)",
    build = function(args)
        local id = resolveEntity(args.target or args)
        local picked = { id = nil }
        return BT.sequence("dig", {
            BT.action("checkShovel", function(ctx)
                local actor = V.actor()
                if not actor then return false end
                local ok = A.hasShovel(actor)
                if not ok then
                    ctx.raiseBlocker("no_shovel", "需要一把铲子才能挖土堆")
                    ctx.lastError = "no_shovel"
                    return false
                end
                ctx.clearBlocker("no_shovel")
                return true
            end),
            BT.action("pick", function(ctx)
                if id then picked.id = id; return true end
                local m = V.nearest("mounds", nil, ctx.blacklisted)
                if not m then return false end
                picked.id, picked.pos = m.id, m.pos
                return true
            end),
            navTo("toMound", function()
                if picked.pos then return picked.pos end
                return picked.id and A.getPosition(picked.id) or nil
            end, 1.8, 14),
            BT.action("dig", function(ctx)
                local ok, err = V.dig(picked.id)
                if not ok then
                    ctx.blacklist(picked.id)
                    ctx.lastError = "dig: " .. tostring(err)
                    return false
                end
                ctx.counters.dug = (ctx.counters.dug or 0) + 1
                return true
            end),
            BT.wait("digSettle", 1.0),
        })
    end,
}

-- 捡地上的东西
DEFS.pickup = {
    desc = "走到掉落物 -> 捡起",
    build = function(args)
        local id = resolveEntity(args.target or args)
        local picked = { id = nil }
        return BT.sequence("pickup", {
            BT.action("pick", function(ctx)
                if id then picked.id = id; return true end
                local it = V.nearest("items", nil, ctx.blacklisted)
                if not it then return false end
                picked.id, picked.pos = it.id, it.pos
                return true
            end),
            navTo("toItem", function()
                if picked.pos then return picked.pos end
                return picked.id and A.getPosition(picked.id) or nil
            end, 1.5, 10),
            BT.action("take", function(ctx)
                local ok = V.take(picked.id)
                ctx.blacklist(picked.id)
                if ok then ctx.counters.picked = (ctx.counters.picked or 0) + 1 end
                return ok
            end),
        })
    end,
}

-- 扫荡: 半径内所有容器/土堆/掉落物,一件接一件,直到没有或超时。
-- 这是"探索不流畅"的解法 —— 不用模型每次说"开那个""再开那个"。
DEFS.sweep = {
    desc = "连续处理附近所有容器/土堆/掉落物,直到清空或超时",
    build = function(args)
        local radius = tonumber(args.radius) or 25
        local deadline = U.now() + (tonumber(args.timeout) or 120) * 1000
        local did = { n = 0 }
        local inner = BT.selector("oneThing", {
            DEFS.loot.build({}),
            DEFS.pickup.build({}),
            DEFS.dig.build({}),
        })
        return BT.sequence("sweep", {
            BT.action("more", function(ctx)
                if U.now() > deadline then return false end
                local origin = V.pos()
                if not origin then return false end
                local function near(e) return e.pos and U.dist(origin, e.pos) <= radius end
                local anyChest = V.nearest("containers", near, ctx.blacklisted)
                local anyItem = V.nearest("items", near, ctx.blacklisted)
                local anyMound = V.nearest("mounds", near, ctx.blacklisted)
                if not (anyChest or anyItem or anyMound) then return false end
                ctx.progress.done = did.n
                return true
            end),
            BT.action("doOne", function(ctx)
                local s = inner.tick(ctx)
                if s ~= BT.RUNNING then
                    did.n = did.n + 1
                    if inner.reset then inner.reset() end
                end
                return BT.RUNNING   -- 永远 RUNNING,靠外层 more 决定何时停
            end),
        })
    end,
}

-- 持续跟随。persist: 不会自己结束。
-- 注意这里不用 navTo: 到达目标不能算"片段完成",否则 Idle 会每两秒重启一次跟随,
-- 表现为角色在玩家身边反复抽搐。跟随的语义是"一直待在这个距离内",所以永远 RUNNING。
DEFS.follow = {
    desc = "持续跟随某个角色(默认玩家),直到被打断",
    persist = true,
    build = function(args)
        local targetId = resolveEntity(args.target or args.id) or V.player()
        local tol = tonumber(args.tol) or 3.0
        local g = nil
        return BT.action("follow", function(ctx)
            if not targetId then targetId = V.player() end
            local pos = targetId and A.getPosition(targetId) or nil
            if not pos then return BT.RUNNING end   -- 目标暂时看不到: 待着,不算失败
            local me = V.pos()
            if not me then return BT.RUNNING end
            ctx.progress.dist = U.round(U.dist(me, pos), 1)

            if U.dist(me, pos) <= tol then
                g = nil                              -- 已跟上,不再下发移动
                return BT.RUNNING
            end
            if not g then
                g = { actor = V.actor(), pos = pos, tol = tol, label = "follow",
                      status = "running", retries = 0, lastIssuedAt = 0 }
            end
            g.pos = pos
            local st = Nav.step(g)
            if st == "failed" then g = nil end       -- 卡住就重建目标,不放弃跟随
            return BT.RUNNING
        end)
    end,
}

-- 随手分装备: 把背包里符合特征的物品交给某人
DEFS.give = {
    desc = "把背包里匹配的物品交给指定角色",
    build = function(args)
        local needle = tostring(args.match or "")
        local toSpec = args.to
        local state = { done = 0 }
        return BT.sequence("give", {
            BT.action("resolve", function(ctx)
                if not toSpec then
                    -- 默认给玩家
                    toSpec = V.player()
                    if not toSpec then return false end
                end
                local guid
                if A.getPosition(toSpec) then guid = toSpec
                else
                    for _, g in ipairs(A.partyMembers()) do
                        local nm = tostring(A.displayName(g) or "")
                        if string.find(string.lower(nm), string.lower(tostring(toSpec)), 1, true) then
                            guid = g; break
                        end
                    end
                end
                if not guid then ctx.lastError = "give: 找不到接收人"; return false end
                ctx.bb.__giveTo = guid
                return true
            end),
            BT.action("move", function(ctx)
                local a = V.actor()
                if not a then return false end
                local items = A.inventoryItems(a)
                local moved = 0
                for _, it in ipairs(items) do
                    local hay = tostring(A.displayName(it) or "") .. " " .. tostring(A.template(it) or "")
                    if needle == "" or U.contains(hay, needle) then
                        if V.give(it, ctx.bb.__giveTo) then
                            moved = moved + 1
                            ctx.counters.moved = (ctx.counters.moved or 0) + 1
                        end
                    end
                end
                state.done = moved
                ctx.progress.items = moved
                return true
            end),
        })
    end,
}

-- 攻击目标
DEFS.attack = {
    desc = "接近目标 -> 攻击",
    build = function(args)
        local id = resolveEntity(args.target or args)
        return BT.sequence("attack", {
            BT.action("pick", function(ctx)
                if not id then
                    local e = V.nearest("npcs")
                    if not e then return false end
                    id = e.id
                end
                return true
            end),
            navTo("toTarget", function() return id and A.getPosition(id) end, 2.0, 20),
            BT.action("hit", function(ctx)
                local ok, err = V.attack(id)
                if not ok then ctx.lastError = "attack: " .. tostring(err) end
                return ok
            end),
        })
    end,
}

-- 说话。瞬时片段。
DEFS.say = {
    desc = "在游戏里说一句话(玩家能看见)",
    build = function(args)
        return BT.action("say", function()
            return V.say(tostring(args.text or args.say or ""))
        end)
    end,
}

-- 回到玩家身边
DEFS.come = {
    desc = "走到玩家身边",
    build = function(args)
        local pid = V.player()
        if not pid then
            return BT.action("noPlayer", function() return false end)
        end
        return navTo("come", function() return A.getPosition(pid) end, tonumber(args.tol) or 3.0, 60)
    end,
}

-- 原地待命一段时间(用来表达"我在这儿等你")
DEFS.wait = {
    desc = "原地待命 N 秒",
    build = function(args)
        return BT.wait("wait", tonumber(args.seconds) or 5)
    end,
}

M.DEFS = DEFS

-- ---------------- 运行器 ----------------

local function newCtx()
    local ctx = {
        progress = {},
        counters = {},
        world = Ctrl.world or {},
        party = {},
        bb = {},          -- 这个 bb 只在单个 macro 生命周期内有效
        log = function(m) U.log("%s", m) end,
        request = function() end,
    }
    -- 黑名单跨 macro 共享(同一个开不了的箱子不该被反复尝试),
    -- 但由 Scheduler 注入,换场景时清空。
    ctx.blacklisted = M.sharedBlacklist or {}

    ctx.raiseBlocker = function(code, msg)
        if M.raiseBlocker then M.raiseBlocker(code, msg) end
    end
    ctx.clearBlocker = function(code)
        if M.clearBlocker then M.clearBlocker(code) end
    end
    ctx.blacklist = function(id)
        if id then ctx.blacklisted[id] = U.now() end
    end
    return ctx
end

-- 启动一个片段。返回 true 或 false, err
function M.start(name, args)
    local def = DEFS[name]
    if not def then return false, "unknown macro: " .. tostring(name) end
    args = type(args) == "table" and args or {}

    -- 同一个片段+同参数不重复启动(模型每轮都喊"去开箱子"的情况)
    local sig = name .. "|" .. tostring(args.target and (args.target.id or args.target.name or args.target.label) or args.id or "")
    if M.current and M.current.sig == sig and M.current.status == "running" then
        return true, "already running"
    end

    local ok, tree = pcall(def.build, args)
    if not ok or not tree then
        return false, "build failed: " .. tostring(tree)
    end

    -- 抢占旧片段: 直接丢弃,不调它的收尾(片段设计上无副作用残留)
    M.current = {
        name = name,
        sig = sig,
        tag = args.tag,          -- 调用方的标识,用来把"完成回执"和"这次请求"对上
        args = args,
        tree = tree,
        ctx = newCtx(),
        startedAt = U.now(),
        deadline = args.timeout and (U.now() + tonumber(args.timeout) * 1000) or nil,
        status = "running",
        persist = def.persist == true,
        progress = {},
    }
    U.log("macro start: %s", sig)
    return true
end

-- 每 tick 推进。返回 status, name, progress
function M.step()
    local cur = M.current
    if not cur then return nil end

    if cur.deadline and U.now() > cur.deadline then
        cur.status = "timeout"
    else
        local ok, status = pcall(BT.tick, cur.tree, cur.ctx)
        if not ok then
            cur.status = "error"
            cur.error = tostring(status)
        elseif status == BT.RUNNING then
            cur.status = "running"
        elseif status == BT.SUCCESS then
            cur.status = "done"
        else
            cur.status = "failed"
            cur.error = cur.ctx.lastError or "conditions not met"
        end
    end

    cur.progress = cur.ctx.progress
    if cur.status ~= "running" then
        M.history[#M.history + 1] = {
            name = cur.name, tag = cur.tag, status = cur.status, error = cur.error,
            progress = cur.progress, ts = U.now(),
            dur = U.round((U.now() - cur.startedAt) / 1000, 1),
        }
        while #M.history > 25 do table.remove(M.history, 1) end
        U.log("macro %s -> %s %s", cur.name, cur.status, tostring(cur.error or ""))
        M.current = nil
        return cur.status, cur.name
    end
    return "running", cur.name, cur.progress
end

function M.abort(reason)
    if not M.current then return false end
    local cur = M.current
    M.history[#M.history + 1] = {
        name = cur.name, tag = cur.tag, status = "aborted", error = reason, ts = U.now(),
    }
    while #M.history > 25 do table.remove(M.history, 1) end
    M.current = nil
    U.log("macro aborted: %s (%s)", cur.name, tostring(reason))
    return true
end

function M.busy() return M.current ~= nil end

function M.describe()
    local cur = M.current
    if not cur then
        return { active = false, recent = M.history[#M.history] }
    end
    return {
        active = true,
        name = cur.name,
        tag = cur.tag,
        status = cur.status,
        elapsed = U.round((U.now() - cur.startedAt) / 1000, 1),
        progress = cur.progress,
        args = cur.args,
    }
end

function M.names()
    local out = {}
    for k, v in pairs(DEFS) do out[#out + 1] = { name = k, desc = v.desc } end
    return out
end

return M
