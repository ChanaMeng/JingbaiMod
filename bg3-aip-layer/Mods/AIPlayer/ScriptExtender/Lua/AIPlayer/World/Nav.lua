-- AIPlayer / World/Nav.lua
-- 目标导航。区别于 Explore 的随机游走: 这是一条"用户/LLM 随时可以下发"的持久目标。
--   goto   {kind="pos", x,y,z}        走到坐标
--   goto   {kind="entity", id="guid"} 走到某个实体(箱子/土堆/NPC/掉落物)
--   goto   {kind="name", name="Chest"} 按名字/模板模糊匹配走到最近的
--   travel {kind="waypoint", id=...}  传送点快速旅行
--   travel {kind="region", id=...}    跨区域
--
-- 进度、卡住、失败都回报给进程外,不静默。
-- 卡住的处理不是"重试同一个点",而是往侧向偏移 6m 再试一次 —— 大多数卡死是贴墙角。

local U = Ext.Require("AIPlayer/Core/Util.lua")
local A = Ext.Require("AIPlayer/World/Actuators.lua")

local Nav = {}

Nav.TRAVEL_OPS = {
    waypoint = { "TeleportToWaypoint", "UseWaypoint", "TravelToWaypoint",
                 "TeleportPartyToWaypoint", "CharacterTeleportToWaypoint", "WaypointTravel" },
    region   = { "TeleportToRegion", "TravelToRegion", "SwitchRegion", "TransitionToRegion" },
}

local function findByName(world, needle)
    local best, bestD = nil, math.huge
    local function scan(list)
        for _, e in ipairs(list or {}) do
            local hay = tostring(e.name or "") .. " " .. tostring(e.tpl or "")
            if U.contains(hay, needle) and (e.dist or 999) < bestD then
                best, bestD = e, e.dist or 999
            end
        end
    end
    scan(world.containers)
    scan(world.mounds)
    scan(world.items)
    scan(world.npcs)
    return best
end

-- 把指令里的 target 解析成坐标。返回 goal 片段或 nil, err
function Nav.resolve(spec, world)
    if type(spec) ~= "table" then return nil, "no target" end
    world = world or { containers = {}, mounds = {}, items = {}, npcs = {} }
    local kind = spec.kind

    if kind == "pos" or (not kind and spec.x) then
        if type(spec.x) ~= "number" or type(spec.z) ~= "number" then return nil, "bad pos" end
        return { kind = "pos", pos = U.v(spec.x, spec.y or 0, spec.z), label = spec.label or "坐标点" }
    end

    if kind == "entity" or (not kind and spec.id) then
        local p = A.getPosition(spec.id)
        if not p then return nil, "entity has no position" end
        local nm = A.displayName(spec.id)
        return { kind = "entity", entity = spec.id, pos = p,
                 label = spec.label or tostring(nm or spec.id) }
    end

    if kind == "name" or (not kind and spec.name) then
        local hit = findByName(world, tostring(spec.name or ""))
        if not hit then return nil, "no nearby match for '" .. tostring(spec.name) .. "'" end
        return { kind = "entity", entity = hit.id, pos = hit.pos, label = tostring(hit.name or hit.tpl) }
    end

    return nil, "unsupported target kind: " .. tostring(kind)
end

-- 传送类目标: 立刻执行,不需要走过去
function Nav.travel(spec)
    local kind = spec.kind
    local ops = Nav.TRAVEL_OPS[kind]
    if not ops then return false, "unsupported travel kind: " .. tostring(kind) end
    local arg = spec.id or spec.name
    for _, name in ipairs(ops) do
        local fn = U.osi(name)
        if fn then
            local ok = pcall(fn, arg)
            if not ok and spec.actor then ok = pcall(fn, spec.actor, arg) end
            if ok then
                U.bindings.travel = name
                U.log("travel via Osi.%s(%s)", name, tostring(arg))
                return true, name
            end
        end
    end
    return false, "no travel function bound"
end

function Nav.newGoal(spec, opts)
    opts = opts or {}
    local world = opts.world
    local target, err = Nav.resolve(spec, world)
    if not target then return nil, err end

    local actor = opts.actor
    if not actor or actor == "" then actor = U.firstWorking("host", { "GetHostCharacter" }) end

    return {
        id = spec.id or spec.name or spec.label or "goal",
        kind = target.kind,
        label = target.label,
        pos = target.pos,
        entity = target.entity,
        actor = actor,
        tol = opts.tol or 1.6,
        issuedAt = U.now(),
        deadline = (opts.timeout and opts.timeout > 0)
            and (U.now() + opts.timeout * 1000) or nil,
        status = "running",
        retries = 0,
        source = opts.source or "remote",
    }
end

-- 每 tick 推进一步。返回 "running" / "arrived" / "failed", reason
function Nav.step(goal)
    if not goal then return "failed", "no goal" end
    if goal.deadline and U.now() > goal.deadline then return "failed", "timeout" end

    local p = A.getPosition(goal.actor)
    if not p then return "failed", "actor has no position" end

    local d = U.dist(p, goal.pos)
    goal.dist = d
    if d <= goal.tol then return "arrived" end

    -- 侧向绕行阶段: 不重新规划,只沿偏移点走一小段
    if goal.detourUntil and U.now() < goal.detourUntil then
        if not goal.lastIssuedAt or U.now() - goal.lastIssuedAt > 400 then
            goal.lastIssuedAt = U.now()
            A.moveTo(goal.actor, goal.detourPoint)
        end
        return "running"
    end

    -- 引擎侧 5Hz 下发足够,但没必要每帧都发同一条指令
    if not goal.lastIssuedAt or U.now() - goal.lastIssuedAt > 400 then
        goal.lastIssuedAt = U.now()
        A.moveTo(goal.actor, goal.pos)
    end

    -- 进度检测
    if not goal.lastPos or U.dist(p, goal.lastPos) > 0.6 then
        goal.lastPos = p
        goal.stuckSince = nil
        return "running"
    end
    goal.stuckSince = goal.stuckSince or U.now()
    if U.now() - goal.stuckSince < 3500 then return "running" end

    -- 卡住: 往侧向推 6m,交替方向,给引擎一个"换个角度"的机会
    goal.retries = goal.retries + 1
    goal.stuckSince = nil
    if goal.retries > 6 then return "failed", "stuck" end

    local dx, dz = goal.pos.x - p.x, goal.pos.z - p.z
    local len = math.sqrt(dx * dx + dz * dz)
    if len < 0.01 then return "failed", "degenerate" end
    local sign = (goal.retries % 2 == 1) and 1 or -1
    local px, pz = -dz / len * 6 * sign, dx / len * 6 * sign
    goal.detourPoint = U.v(p.x + dx / len * 4 + px, p.y, p.z + dz / len * 4 + pz)
    goal.detourUntil = U.now() + 2500
    U.log("goal '%s' stuck (retry %d) -> detour", tostring(goal.label), goal.retries)
    return "running"
end

-- 战斗/对话结束后清掉过期的卡死计时,否则一恢复就误判
function Nav.resetStuck(goal)
    if not goal then return end
    goal.lastPos = nil
    goal.stuckSince = nil
    goal.detourUntil = nil
end

function Nav.describe(goal)
    if not goal then return nil end
    return {
        label = goal.label,
        status = goal.status,
        dist = goal.dist and U.round(goal.dist, 1) or nil,
        actor = goal.actor,
        retries = goal.retries,
        source = goal.source,
    }
end

return Nav
