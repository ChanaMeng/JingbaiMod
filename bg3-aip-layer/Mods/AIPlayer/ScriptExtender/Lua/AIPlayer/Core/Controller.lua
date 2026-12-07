-- AIPlayer / Core/Controller.lua
-- 具身控制器: AI 的"实体"。
--
-- 设计要点(这是整个模组的地基):
--   1. AI 控制的是**一个具体角色**,不是"全队",也不是"玩家正在操作的人"。
--      所以不存在抢输入的问题 —— 玩家按 WASD 时,AI 在驱动另一个 guid。
--   2. 所有动作都必须显式带上这个 actor。绝不允许隐式落到 GetHostCharacter(),
--      那是玩家,一碰就打架。
--   3. 绑定关系可以随时换(!aibind),不重启、不重开档。
--
-- 绑定策略(优先级从高到低):
--   a) 控制台/远端显式指定 !aibind <名字或guid>
--   b) 存档里记住的上次绑定(binding.json)
--   c) 自动: 队伍里第一个不是 host 的成员 —— 这就是"非玩家控制的角色"
--   d) 兜底: host(单人开局没有队友时,退化成"我替你走")

local U = Ext.Require("AIPlayer/Core/Util.lua")
local A = Ext.Require("AIPlayer/World/Actuators.lua")

local C = {}

C.actor = nil        -- 当前被控角色 guid
C.boundAt = nil
C.boundBy = nil      -- "console" | "auto" | "restore"
C.lastAutoTry = 0

local BIND_FILE = "AIPlayer/binding.json"

-- ---------------- 存档绑定关系 ----------------
-- 跨存档记忆: 玩家不想每次进游戏都 !aibind 一次

local function saveBinding(guid, name)
    pcall(function()
        Ext.IO.SaveFile(BIND_FILE, Ext.Json.Stringify({ guid = guid, name = name or "", at = U.now() }))
    end)
end

local function loadBinding()
    local ok, raw = pcall(function() return Ext.IO.LoadFile(BIND_FILE) end)
    if not ok or type(raw) ~= "string" or raw == "" then return nil end
    local okJ, data = pcall(function() return Ext.Json.Parse(raw) end)
    if okJ and type(data) == "table" then return data end
    return nil
end

-- ---------------- 角色解析 ----------------

-- 名字 -> guid。支持模糊: "Shadow" 命中 "Shadowheart"
local function findByFuzzyName(needle)
    needle = string.lower(tostring(needle or ""))
    if needle == "" then return nil end
    local pool = {}
    for _, g in ipairs(A.partyMembers() or {}) do pool[#pool + 1] = g end
    -- 队伍里没有也允许绑定场上任意角色(比如召唤物、临时同伴)
    local w = C.world and C.world.npcs or {}
    for _, e in ipairs(w) do if e.id then pool[#pool + 1] = e.id end end

    local seen = {}
    for _, g in ipairs(pool) do
        if not seen[g] then
            seen[g] = true
            local nm = tostring(A.displayName(g) or "")
            local tpl = tostring(A.template(g) or "")
            if string.find(string.lower(nm), needle, 1, true)
                or string.find(string.lower(tpl), needle, 1, true) then
                return g, nm
            end
        end
    end
    return nil
end

-- 自动挑一个: 队伍里第一个 != host 的活人
local function pickAuto()
    local host = U.firstWorking("host", { "GetHostCharacter" })
    for _, g in ipairs(A.partyMembers() or {}) do
        if g and g ~= host then
            local hp = A.hp(g)
            if hp == nil or hp > 0 then
                return g, A.displayName(g) or g
            end
        end
    end
    return nil
end

-- ---------------- 公共 API ----------------

function C.bind(spec, by)
    if spec == nil or spec == "" then return nil, "empty binding" end
    local guid, name
    -- 已经是 guid 形式(GUID 里必然有 '-')就直接认,但也校验一下存在性
    if type(spec) == "string" and string.find(spec, "%-") then
        if A.getPosition(spec) then
            guid, name = spec, A.displayName(spec)
        end
    end
    if not guid then
        guid, name = findByFuzzyName(spec)
    end
    if not guid then return nil, "找不到角色: " .. tostring(spec) end

    C.actor = guid
    C.boundAt = U.now()
    C.boundBy = by or "console"
    saveBinding(guid, tostring(name or ""))
    U.log("controller bound to %s (%s) by %s", tostring(name), tostring(guid), C.boundBy)
    A.notify("[AI] 已接管 " .. tostring(name or guid))
    return guid, name
end

function C.unbind()
    C.actor = nil
    C.boundAt = nil
    C.boundBy = nil
    U.log("controller unbound")
end

-- 每次取 actor 都过一遍: 被控角色死了/离队了/切场景丢了引用,就重新绑
function C.get()
    if C.actor then
        local p = A.getPosition(C.actor)
        if p then
            local hp = A.hp(C.actor)
            if hp == nil or hp > 0 then return C.actor end
            -- 倒地: 不换绑,但也不驱动它(让玩家去救)。返回 nil 表示"暂时无实体"。
            return nil
        end
        -- 引用失效(读档/换场景)
        U.log("controller actor lost, rebinding")
        C.actor = nil
    end

    -- 自动绑定限频,不要每 tick 都扫全队
    if U.now() - (C.lastAutoTry or 0) < 3000 then return nil end
    C.lastAutoTry = U.now()

    local saved = loadBinding()
    if saved and saved.guid and A.getPosition(saved.guid) then
        C.actor, C.boundAt, C.boundBy = saved.guid, U.now(), "restore"
        U.log("controller restored to %s", tostring(saved.name))
        return C.actor
    end

    local guid, name = pickAuto()
    if guid then
        C.actor, C.boundAt, C.boundBy = guid, U.now(), "auto"
        saveBinding(guid, tostring(name or ""))
        U.log("controller auto-bound to %s", tostring(name))
        A.notify("[AI] 自动接管 " .. tostring(name or guid) .. " (用 !aibind 换人)")
        return C.actor
    end

    -- 单人开局: 退化成 host
    local host = U.firstWorking("host", { "GetHostCharacter" })
    if host then
        C.actor, C.boundAt, C.boundBy = host, U.now(), "auto-host"
        U.log("controller fallback to host")
        return host
    end
    return nil
end

-- 玩家角色 guid(用于"跟随"/"别挡路"判断)。
-- 注意: 如果 AI 控的就是 host(单人退化),这里返回 nil,避免 AI 跟着自己走。
function C.playerChar()
    local host = U.firstWorking("host", { "GetHostCharacter" })
    if not host then return nil end
    if C.actor == host then return nil end
    return host
end

function C.isMine(guid)
    return C.actor ~= nil and guid ~= nil and C.actor == guid
end

function C.describe()
    if not C.actor then return { bound = false } end
    return {
        bound = true,
        actor = C.actor,
        name = A.displayName(C.actor) or C.actor,
        by = C.boundBy,
        pos = A.getPosition(C.actor),
        hp = select(1, A.hp(C.actor)),
        maxhp = select(2, A.hp(C.actor)),
    }
end

-- Perception 每轮会更新 C.world,用于按名字查场上单位
function C.setWorld(w) C.world = w end

return C
