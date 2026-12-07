-- AIPlayer / World/Actuators.lua
-- 执行器: 语义操作 → Osiris 实际函数。
-- BG3 的 Osiris 函数名没有完整公开文档,同一个语义在不同版本里可能叫不同名字。
-- 所以这里全部是"候选表 + 首次成功即缓存"的模式,失败只返回 nil,绝不抛异常。

local U = Ext.Require("AIPlayer/Core/Util.lua")

local A = {}
A.log = {}

local function note(key, msg)
    A.log[#A.log + 1] = key .. ": " .. msg
    if #A.log > 100 then table.remove(A.log, 1) end
end

-- ---------------- 读取类 ----------------

function A.getPosition(char)
    if not char then return nil end
    local ok, a, b, c = pcall(Osi.GetPosition, char)
    if ok then
        if type(a) == "table" and a.x then return U.v(a.x, a.y or 0, a.z or 0) end
        if type(a) == "number" and type(c) == "number" then return U.v(a, b or 0, c) end
    end
    -- 退路:走 ECS 变换组件(字段名在实际版本里可能是 World/Translate 或 Position)
    local okE, ent = pcall(Ext.Entity.Get, char)
    if okE and ent then
        for _, path in ipairs({ "Transform.World.Translate", "Transform.World.Position", "Transform.Position" }) do
            local node = ent
            local good = true
            for part in string.gmatch(path, "[^%.]+") do
                local okP, nxt = pcall(function() return node[part] end)
                if okP and nxt ~= nil then node = nxt else good = false break end
            end
            if good and type(node) == "table" and node.x then
                return U.v(node.x, node.y or 0, node.z or 0)
            end
        end
    end
    return nil
end

function A.template(guid)
    local v = U.firstWorking("template", { "GetTemplate", "GetTemplateFromItem", "GetDisplayName" }, guid)
    return v
end

function A.displayName(guid)
    local v = U.firstWorking("displayName", { "GetDisplayName", "GetName", "GetDisplayNameFromItem" }, guid)
    if v == nil then v = A.template(guid) end
    return v
end

function A.isCharacter(guid)
    local v = U.firstWorking("isCharacter", { "IsCharacter", "IsNPC", "CharacterIsPartyMember" }, guid)
    if v ~= nil then return v == 1 or v == true end
    return nil
end

function A.hp(char)
    local ok, a, b = pcall(Osi.GetHitpoints, char)
    if ok and type(a) == "number" then return a, b end
    local r = U.firstWorking("hp", { "GetHitpoints", "GetCurrentHitpoints" }, char)
    if r then return r, nil end
    return nil, nil
end

function A.armor(char)
    local r = U.firstWorking("ac", { "GetArmor", "GetAC", "GetArmourClass" }, char)
    if type(r) == "number" then return r end
    return nil
end

function A.level(char)
    local r = U.firstWorking("level", { "GetLevel", "GetCharacterLevel" }, char)
    if type(r) == "number" then return r end
    return nil
end

function A.inventoryItems(char)
    for _, name in ipairs({ "GetInventoryItems", "GetItemsInInventory", "GetInventory" }) do
        local fn = U.osi(name)
        if fn then
            local ok, res = pcall(fn, char)
            if ok and type(res) == "table" then
                U.bindings.inventory = name
                return res
            end
        end
    end
    note("inventory", "no enumerator found")
    return {}
end

-- 背包枚举有缓存: 行为树每 200ms tick 一次,不能每次都全量查
local invCache = { at = 0, char = nil, items = {} }

function A.inventoryCached(char, ttlMs)
    local now = U.now()
    if invCache.char == char and now - invCache.at < (ttlMs or 1500) then
        return invCache.items
    end
    local items = A.inventoryItems(char)
    invCache.at, invCache.char, invCache.items = now, char, items
    return items
end

function A.containerItems(container)
    for _, name in ipairs({ "GetItemsInContainer", "GetContainerItems", "GetInventoryItems" }) do
        local fn = U.osi(name)
        if fn then
            local ok, res = pcall(fn, container)
            if ok and type(res) == "table" then
                U.bindings.containerItems = name
                return res
            end
        end
    end
    return nil
end

function A.hasShovel(char)
    local items = A.inventoryCached(char)
    for _, it in ipairs(items) do
        local tpl = tostring(A.template(it) or "")
        local nm = tostring(A.displayName(it) or "")
        if U.contains(tpl, "shovel") or U.contains(tpl, "digger") or U.contains(nm, "铲") then
            return true, it
        end
    end
    return false, nil
end

function A.inCombat(char)
    local v = U.firstWorking("inCombat", { "IsInCombat", "IsCombatActive" }, char or "")
    if v == nil then
        local any = U.firstWorking("combatActive", { "IsCombatActive" })
        return any == 1 or any == true
    end
    return v == 1 or v == true
end

-- 当前是不是这个角色的回合。返回 true/false,或者 nil 表示查不到。
-- 用途: 战斗里 AI 只在自己回合动作,否则会去点不属于它的按钮。
function A.isMyTurn(char)
    if not char then return nil end
    local r = U.firstWorking("isMyTurn",
        { "IsCurrentTurn", "IsCurrentTurnCharacter", "CharacterIsCurrentTurn",
          "IsActiveCharacter", "GetActiveCharacter", "IsTurnOwner" }, char)
    if type(r) == "boolean" then return r end
    if type(r) == "number" then return r == 1 end
    if type(r) == "string" then return r == char end
    return nil
end

function A.partyMembers()
    for _, name in ipairs({ "GetPartyMembers", "GetAllPartyMembers", "GetPlayerPartyMembers" }) do
        local fn = U.osi(name)
        if fn then
            local ok, res = pcall(fn)
            if ok and type(res) == "table" and #res > 0 then
                U.bindings.party = name
                return res
            end
        end
    end
    local host = U.firstWorking("host", { "GetHostCharacter" })
    if host then return { host } end
    return {}
end

-- ---------------- 写入类 ----------------

-- 移动:优先位置语义,退化为坐标三参
function A.moveTo(char, pos)
    if not char or not pos then return false end
    local fn = U.osi("CharacterMoveToPosition") or U.osi("MoveToPosition") or U.osi("CharacterMoveTo")
    if not fn then
        note("move", "CharacterMoveToPosition missing")
        return false
    end
    local ok = pcall(fn, char, { x = pos.x, y = pos.y, z = pos.z })
    if not ok then ok = pcall(fn, char, pos.x, pos.y, pos.z) end
    if not ok then ok = pcall(fn, char, { x = pos.x, z = pos.z }) end
    if ok then U.bindings.move = "CharacterMoveToPosition" end
    return ok
end

function A.openContainer(char, item)
    for _, name in ipairs({ "OpenItem", "PlayerOpenContainer", "OpenContainer", "OpenInventory" }) do
        local fn = U.osi(name)
        if fn then
            local ok = pcall(fn, char, item)
            if not ok then ok = pcall(fn, item, char) end
            if ok then
                U.bindings.open = name
                return true, name
            end
        end
    end
    note("open", "no working open function")
    return false
end

function A.dig(char, mound)
    for _, name in ipairs({ "DigUpDirtMound", "DigUp", "DigItem", "Dig", "UseDigger", "UseShovel" }) do
        local fn = U.osi(name)
        if fn then
            local ok = pcall(fn, char, mound)
            if ok then
                U.bindings.dig = name
                return true, name
            end
        end
    end
    note("dig", "no working dig function")
    return false
end

function A.transferItem(item, toChar)
    for _, name in ipairs({ "ItemToInventory", "MoveItemToInventory", "AddItemToInventory", "ItemToCharacter" }) do
        local fn = U.osi(name)
        if fn then
            local ok = pcall(fn, item, toChar)
            if ok then
                U.bindings.transfer = name
                return true, name
            end
        end
    end
    note("transfer", "no working transfer function")
    return false
end

function A.useSpell(char, spell, target)
    for _, name in ipairs({ "UseSpell", "CastSpell", "CharacterUseSpell" }) do
        local fn = U.osi(name)
        if fn then
            local ok = pcall(fn, char, spell, target)
            if not ok then ok = pcall(fn, char, spell) end
            if ok then
                U.bindings.spell = name
                return true, name
            end
        end
    end
    return false
end

function A.useItem(char, item, target)
    for _, name in ipairs({ "UseItem", "CharacterUseItem", "ConsumeItem" }) do
        local fn = U.osi(name)
        if fn then
            local ok = pcall(fn, char, item, target)
            if not ok then ok = pcall(fn, char, item) end
            if ok then
                U.bindings.useItem = name
                return true, name
            end
        end
    end
    return false
end

function A.endTurn(char)
    local fn = U.osi("EndTurn")
    if not fn then return false end
    local ok = pcall(fn, char)
    if not ok then ok = pcall(fn) end
    return ok
end

-- 给玩家看的提示。找不到 toast 就退回控制台 + 状态文件里的 blockers
function A.notify(text)
    for _, name in ipairs({ "ShowNotification", "DisplayNotification", "ShowToast", "DisplayText", "PostMessageToUser" }) do
        local fn = U.osi(name)
        if fn then
            local ok = pcall(fn, text)
            if ok then
                U.bindings.notify = name
                U.log("notify: %s", text)
                return true, name
            end
        end
    end
    U.log("notify(fallback): %s", text)
    return false
end

-- 对话选择:最不确定的一环。有就调,没有就报告缺失(交给进程外按键注入兜底)
function A.chooseDialog(index)
    for _, name in ipairs({ "ChooseDialogOption", "SelectDialogOption", "SetDialogChoice", "ChooseDialogAnswer" }) do
        local fn = U.osi(name)
        if fn then
            local ok = pcall(fn, index)
            if ok then
                U.bindings.dialogChoose = name
                return true, name
            end
        end
    end
    return false
end

function A.bindingsSummary()
    local out = {}
    for k, v in pairs(U.bindings) do out[k] = v end
    return out
end

function A.notes() return A.log end

return A
