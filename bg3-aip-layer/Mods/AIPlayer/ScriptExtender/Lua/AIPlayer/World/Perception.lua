-- AIPlayer / World/Perception.lua
-- 生成"AI 看到的世界"。原则: 尽量全,但只写进 state.json,不主动念给玩家。
-- 空间查询优先用 Ext.Level 的球体扫描;失败则退化为低频全量变换组件扫描。

local U = Ext.Require("AIPlayer/Core/Util.lua")
local A = Ext.Require("AIPlayer/World/Actuators.lua")

local P = {}

P.cfg = {
    radius = 22,
    maxContainers = 24,
    maxItems = 40,
    maxNpcs = 16,
    scanEveryTicks = 4,     -- 全量退化扫描的降频
}

local cache = { tick = 0, all = {} }

local CONTAINER_PAT = { "chest", "crate", "barrel", "sack", "pouch", "coffin", "strongbox",
                        "wardrobe", "backpack", "desk", "dresser", "basket", "urn", "vase" }
local MOUND_PAT = { "dig", "dirt", "mound", "grave", "buried", "burial" }

local function toGuid(e)
    if type(e) == "string" then return e end
    if type(e) == "table" or type(e) == "userdata" then
        local ok, g = pcall(function() return e.Entity or e.entity or e.Guid end)
        if ok and g then return tostring(g) end
    end
    return tostring(e)
end

-- 球体扫描: 每个签名只试一次,成功即缓存
local function sweep(pos, radius)
    if type(Ext.Level) ~= "table" and type(Ext.Level) ~= "userdata" then return nil end
    local attempts = {
        { "TestSphere", { pos, radius } },
        { "TestSphere", { pos.x, pos.y, pos.z, radius } },
        { "TestBox", { { x = pos.x - radius, y = pos.y - radius, z = pos.z - radius },
                       { x = pos.x + radius, y = pos.y + radius, z = pos.z + radius } } },
    }
    for _, a in ipairs(attempts) do
        local fn = nil
        local okF, f = pcall(function() return Ext.Level[a[1]] end)
        if okF then fn = f end
        if type(fn) == "function" then
            local ok, res = pcall(fn, table.unpack(a[2]))
            if ok and type(res) == "table" then
                U.bindings.sweep = a[1]
                local out = {}
                for _, e in ipairs(res) do out[#out + 1] = toGuid(e) end
                return out
            end
        end
    end
    return nil
end

-- 退化:遍历所有带变换组件的实体(重,降到每 N tick 一次)
local function sweepFallback(tick)
    if tick - cache.tick < P.cfg.scanEveryTicks then return cache.all end
    cache.tick = tick
    local out = {}
    local ok, ents = pcall(function()
        return Ext.Entity.GetAllEntitiesWithComponent("ls::TransformComponent")
    end)
    if ok and type(ents) == "table" then
        local n = 0
        for _, e in ipairs(ents) do
            n = n + 1
            if n > 4000 then break end
            out[#out + 1] = toGuid(e)
        end
    end
    cache.all = out
    if #out > 0 then U.bindings.sweep = "TransformComponent-scan" end
    return out
end

local function classify(tpl, guid)
    local t = tostring(tpl or "")
    local lower = string.lower(t)
    for _, p in ipairs(MOUND_PAT) do
        if string.find(lower, p, 1, true) then return "mound" end
    end
    for _, p in ipairs(CONTAINER_PAT) do
        if string.find(lower, p, 1, true) then return "container" end
    end
    local isChar = A.isCharacter(guid)
    if isChar == true then return "npc" end
    if isChar == nil and string.find(lower, "^s_") then return "npc" end
    return "item"
end

function P.snapshot(tick, centerGuid)
    -- 扫描中心是 AI 自己的角色,不是玩家。
    -- 这意味着 AI 掉队时会真的"看不见"玩家那边的东西 —— 这是有意的:
    -- 一个陪玩的角色需要知道的是自己周围有什么,而不是远程透视。
    local leader = centerGuid or U.firstWorking("host", { "GetHostCharacter" })
    local pos = A.getPosition(leader)
    local world = {
        tick = tick,
        actor = leader,
        pos = pos,
        degraded = false,
        containers = {},
        mounds = {},
        items = {},
        npcs = {},
        counts = {},
    }
    if not pos then
        world.degraded = true
        world.reason = "no position"
        return world
    end

    local guids = sweep(pos, P.cfg.radius)
    if not guids then
        guids = sweepFallback(tick)
        world.degraded = (#guids == 0)
        world.reason = world.degraded and "no spatial query" or nil
    end

    local buckets = { container = {}, mound = {}, item = {}, npc = {} }
    for _, g in ipairs(guids) do
        if g ~= leader and g ~= "nil" then
            local p = A.getPosition(g)
            if p and U.dist(p, pos) <= P.cfg.radius then
                local tpl = A.template(g)
                local kind = classify(tpl, g)
                buckets[kind][#buckets[kind] + 1] = {
                    id = g,
                    tpl = tpl,
                    name = A.displayName(g),
                    pos = p,
                    dist = U.round(U.dist(p, pos), 1),
                }
            end
        end
    end

    local function trim(list, max, sortFn)
        table.sort(list, sortFn or function(a, b) return a.dist < b.dist end)
        while #list > max do table.remove(list) end
        return list
    end

    world.containers = trim(buckets.container, P.cfg.maxContainers)
    world.mounds = trim(buckets.mound, P.cfg.maxContainers)
    world.items = trim(buckets.item, P.cfg.maxItems)
    world.npcs = trim(buckets.npc, P.cfg.maxNpcs)
    world.counts = {
        containers = #world.containers,
        mounds = #world.mounds,
        items = #world.items,
        npcs = #world.npcs,
    }
    world.reachableRadius = P.cfg.radius
    return world
end

-- 队伍状态(含背包摘要)
function P.partyState()
    local out = {}
    for _, c in ipairs(A.partyMembers()) do
        local hp, maxhp = A.hp(c)
        local items = A.inventoryItems(c)
        out[#out + 1] = {
            id = c,
            name = A.displayName(c),
            hp = hp,
            maxhp = maxhp,
            ac = A.armor(c),
            level = A.level(c),
            downed = (hp ~= nil and hp <= 0),
            items = #items,
            pos = A.getPosition(c),
        }
    end
    return out
end

return P
