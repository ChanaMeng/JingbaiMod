-- AIPlayer / Skills/Verbs.lua
-- 原子动作。每个函数只做一件事,最长不超过一次引擎调用(或一次寻路推进)。
--
-- 这里放的是"手",不是"脑":
--   Verbs 不做判断 —— 不决定"要不要开这个箱子",只负责"如果让它开,怎么开"。
--   判断在上层 Macro(短序列)和模型(长决策)。
--
-- 统一约定:
--   * 所有动作默认作用于 Controller 绑定的角色,不需要调用方传 actor。
--   * 返回 ok, detail。失败不抛异常,只返回 false + 原因字符串。
--   * 绝不隐式回落到 host —— 那是玩家,会抢输入。

local U = Ext.Require("AIPlayer/Core/Util.lua")
local A = Ext.Require("AIPlayer/World/Actuators.lua")
local Ctrl = Ext.Require("AIPlayer/Core/Controller.lua")

local V = {}

function V.actor()
    return Ctrl.get()
end

function V.pos()
    local a = Ctrl.get()
    if not a then return nil end
    return A.getPosition(a)
end

-- ---------------- 移动 ----------------

-- 单步推进: 朝目标走一小步。外层每 tick 调一次,或由 Macro 在循环里推。
-- 返回 "running" | "arrived" | "no_actor"
function V.stepToward(pos, tol)
    local a = Ctrl.get()
    if not a or not pos then return "no_actor" end
    local p = A.getPosition(a)
    if not p then return "no_actor" end
    if U.dist(p, pos) <= (tol or 1.6) then return "arrived" end
    A.moveTo(a, pos)
    return "running"
end

function V.distanceTo(pos)
    local p = V.pos()
    if not p or not pos then return nil end
    return U.dist(p, pos)
end

-- 立即传送类(传送点/跨区域)
function V.travel(spec)
    local Nav = Ext.Require("AIPlayer/World/Nav.lua")
    return Nav.travel(spec)
end

-- ---------------- 交互 ----------------

function V.open(containerId)
    local a = Ctrl.get()
    if not a then return false, "no_actor" end
    if not containerId then return false, "no_target" end
    return A.openContainer(a, containerId)
end

function V.dig(moundId)
    local a = Ctrl.get()
    if not a then return false, "no_actor" end
    if not moundId then return false, "no_target" end
    -- 挖土需要铲子,先查一次。没有就明确报错,让上层去要。
    local has, shovel = A.hasShovel(a)
    if not has then return false, "no_shovel" end
    local ok, used = A.dig(a, moundId)
    if ok then U.log("dig via %s (shovel %s)", tostring(used), tostring(shovel)) end
    return ok, used
end

-- 捡起指定物品。优先转移到自己背包。
function V.take(itemId)
    local a = Ctrl.get()
    if not a or not itemId then return false, "no_actor" end
    return A.transferItem(itemId, a)
end

-- 把物品交给别人(分装备)
function V.give(itemId, toGuid)
    if not itemId or not toGuid then return false, "bad_args" end
    local ok, used = A.transferItem(itemId, toGuid)
    if ok then U.log("give %s -> %s via %s", tostring(itemId), tostring(toGuid), tostring(used)) end
    return ok, used
end

-- 一次把容器/地面上的东西全拿走。返回拿走数量。
-- 引擎若能枚举容器内容就优先用,否则退化成"捡容器附近的散落物"。
function V.takeAll(containerId, aroundPos, radius)
    local a = Ctrl.get()
    if not a then return 0 end
    local moved = 0

    if containerId then
        local inside = A.containerItems and A.containerItems(containerId)
        if inside then
            for _, it in ipairs(inside) do
                if A.transferItem(it, a) then moved = moved + 1 end
            end
        end
    end

    if moved == 0 and aroundPos then
        local w = Ctrl.world
        for _, it in ipairs((w and w.items) or {}) do
            if it.pos and U.dist(it.pos, aroundPos) <= (radius or 2.5) then
                if A.transferItem(it.id, a) then moved = moved + 1 end
            end
        end
    end
    return moved
end

-- ---------------- 战斗 ----------------

function V.attack(targetId)
    local a = Ctrl.get()
    if not a or not targetId then return false, "no_actor" end
    -- 优先普通攻击;拿不到就让模型给 spell 名
    for _, name in ipairs({ "CharacterAttack", "Attack", "CharacterWeaponAttack" }) do
        local fn = U.osi(name)
        if fn then
            local ok = pcall(fn, a, targetId)
            if ok then U.bindings.attack = name; return true, name end
        end
    end
    return false, "no_attack_binding"
end

function V.cast(spellId, targetId)
    local a = Ctrl.get()
    if not a or not spellId then return false, "no_actor" end
    return A.useSpell(a, spellId, targetId)
end

function V.endTurn()
    local a = Ctrl.get()
    if not a then return false, "no_actor" end
    return A.endTurn(a)
end

-- 残血自救: 背包里找治疗药水灌自己。返回药水名或 nil
function V.drinkPotion()
    local a = Ctrl.get()
    if not a then return nil end
    for _, it in ipairs(A.inventoryItems(a)) do
        local nm = tostring(A.displayName(it) or "")
        if U.contains(nm, "Potion") or U.contains(nm, "Healing") or U.contains(nm, "药") then
            if A.useItem(a, it, a) then return nm end
        end
    end
    return nil
end

-- ---------------- 说话 ----------------

-- 在游戏里出声。三个通道依次尝试:
--   toast 通知 → 战斗日志 → 控制台
-- 这是"AI 陪玩"的可见性来源: 玩家不用切窗口就能看到 AI 说了什么。
function V.say(text)
    if not text or text == "" then return false end
    local prefix = (Ctrl.actor and A.displayName(Ctrl.actor)) or "AI"
    local line = tostring(prefix) .. ": " .. tostring(text)
    local ok = A.notify(line)
    -- 通知失败也至少要留在日志里,不能静默
    U.log("say %s", line)
    return ok
end

-- ---------------- 查询辅助 ----------------

-- 找最近的某类目标。kind = "containers"|"mounds"|"items"|"npcs"
-- filter(item) -> bool,可选
function V.nearest(kind, filter, blacklist)
    local w = Ctrl.world
    if not w then return nil end
    local p = V.pos()
    local best, bestD = nil, math.huge
    for _, e in ipairs(w[kind] or {}) do
        if not (blacklist and blacklist[e.id]) then
            if not filter or filter(e) then
                local d = (p and e.pos) and U.dist(p, e.pos) or e.dist or 9999
                if d < bestD then best, bestD = e, d end
            end
        end
    end
    if best then best.dist = bestD end
    return best, bestD
end

-- 玩家角色(用于跟随)。单人退化时返回 nil。
function V.player()
    return Ctrl.playerChar()
end

return V
