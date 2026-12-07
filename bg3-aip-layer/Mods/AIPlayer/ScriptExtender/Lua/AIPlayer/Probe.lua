-- AIPlayer / Probe.lua
-- 能力探测。BG3 的 Osiris 函数名没有权威文档,所以先跑这个,把"这台机器上到底有什么"写出来,
-- 再把结果回填到 World/Actuators.lua 的候选表里。
-- 调用: 控制台 !aiprobe

local U = Ext.Require("AIPlayer/Core/Util.lua")
local Bridge = Ext.Require("AIPlayer/Core/Bridge.lua")

local Probe = {}

-- 覆盖本项目需要的语义,逐一确认存在性
Probe.candidates = {
    identity = { "GetHostCharacter", "GetPartyMembers", "GetAllPartyMembers", "GetPlayerPartyMembers",
                 "IsPlayer", "IsPartyFollower", "IsCharacter", "GetTemplate", "GetDisplayName", "GetName" },
    position = { "GetPosition", "GetPositionX", "CharacterGetPosition", "GetPositionFromEntity" },
    move     = { "CharacterMoveToPosition", "MoveToPosition", "CharacterMoveTo", "MoveTo", "TeleportToPosition" },
    combat   = { "IsInCombat", "EnterCombat", "EndTurn", "GetHitpoints", "GetArmor", "GetAC", "GetLevel",
                 "GetArmorClass", "HasActionResource", "GetActionPoints" },
    item     = { "GetInventoryItems", "GetItemsInInventory", "GetInventory", "ItemToInventory",
                 "MoveItemToInventory", "AddItemToInventory", "ItemToCharacter", "TemplateAddTo",
                 "GetItemsInContainer", "GetContainerItems", "OpenItem", "OpenContainer", "PlayerOpenContainer",
                 "UseItem", "CharacterUseItem", "ConsumeItem", "GetItemPosition", "DropItem" },
    dig      = { "DigUpDirtMound", "DigUp", "DigItem", "Dig", "UseDigger", "UseShovel", "ShovelDig",
                 "RevealDigSpot", "ItemIsDigSpot" },
    travel   = { "TeleportToWaypoint", "UseWaypoint", "TravelToWaypoint", "TeleportPartyToWaypoint",
                 "CharacterTeleportToWaypoint", "WaypointTravel", "TeleportToRegion", "TravelToRegion",
                 "SwitchRegion", "TransitionToRegion", "TeleportToPosition", "TeleportPartyToPosition",
                 "GetWaypoints", "GetAllWaypoints", "GetCurrentRegion", "GetRegionName" },
    marker   = { "GetQuestMarkerPosition", "GetQuestMarkers", "GetWaypointPosition", "GetMarkerPosition",
                 "GetActiveQuestMarkers", "GetCustomMarkerPosition" },
    dialog   = { "GetDialogOptions", "GetCurrentDialogOptions", "GetDialogChoices", "ChooseDialogOption",
                 "SelectDialogOption", "SetDialogChoice", "ChooseDialogAnswer", "IsInDialog", "GetDialogSpeaker",
                 "StartDialog", "StopDialog" },
    quest    = { "GetQuestState", "GetAllQuests", "GetJournalQuests", "GetQuestObjective",
                 "SetQuestState", "GetObjectiveState", "IsQuestActive" },
    ui       = { "ShowNotification", "DisplayNotification", "ShowToast", "DisplayText", "PostMessageToUser",
                 "ShowMessageBox" },
    misc     = { "GetDistanceTo", "HasLineOfSight", "CanSee", "GetHostilityLevelToward", "IsEnemy",
                 "GetInventoryWeight", "IsOverloaded" },
}

local function exists(name)
    local fn = U.osi(name)
    return fn ~= nil
end

-- 尝试列出 Osi 里所有函数名(不同版本可能是 table / userdata,失败就算了)
local function enumerateOsi()
    local names = {}
    local ok = pcall(function()
        for k, v in pairs(Osi) do
            if type(k) == "string" and type(v) == "function" then names[#names + 1] = k end
        end
    end)
    if not ok or #names == 0 then return nil end
    table.sort(names)
    return names
end

local function dumpTransform(guid)
    local ok, ent = pcall(Ext.Entity.Get, guid)
    if not ok or not ent then return "no entity" end
    local parts = {}
    pcall(function()
        for k, v in pairs(ent) do
            if type(k) == "string" then parts[#parts + 1] = k .. " :: " .. type(v) end
        end
    end)
    table.sort(parts)
    local out = table.concat(parts, "\n")
    if #out > 4000 then out = string.sub(out, 1, 4000) .. "\n...(truncated)" end
    return out
end

function Probe.run()
    local report = {
        version = U.VERSION,
        ts = U.now(),
        found = {},
        missing = {},
        counts = {},
        osiEnumerationAvailable = false,
        osiNames = nil,
        levelKeys = nil,
        transformDump = nil,
        bindings = U.bindings,
    }

    for group, list in pairs(Probe.candidates) do
        report.found[group] = {}
        report.missing[group] = {}
        for _, name in ipairs(list) do
            if exists(name) then
                report.found[group][#report.found[group] + 1] = name
            else
                report.missing[group][#report.missing[group] + 1] = name
            end
        end
        report.counts[group] = #report.found[group]
    end

    local names = enumerateOsi()
    if names then
        report.osiEnumerationAvailable = true
        -- 只保留看起来相关的,避免文件过大
        local keep = {}
        for _, n in ipairs(names) do
            local lower = string.lower(n)
            if string.find(lower, "dig") or string.find(lower, "shovel") or string.find(lower, "container")
                or string.find(lower, "dialog") or string.find(lower, "quest") or string.find(lower, "journal")
                or string.find(lower, "inventory") or string.find(lower, "position") or string.find(lower, "move")
                or string.find(lower, "spell") or string.find(lower, "attack") then
                keep[#keep + 1] = n
            end
        end
        report.osiNames = keep
        report.totalOsiFunctions = #names
    end

    local okLevel = pcall(function()
        local keys = {}
        for k, v in pairs(Ext.Level) do
            if type(k) == "string" then keys[#keys + 1] = k .. " :: " .. type(v) end
        end
        table.sort(keys)
        report.levelKeys = keys
    end)
    if not okLevel then report.levelKeys = { "enumeration failed" } end

    local host = U.firstWorking("host", { "GetHostCharacter" })
    if host then
        report.host = tostring(host)
        report.template = tostring(U.firstWorking("template", { "GetTemplate" }, host))
        report.transformDump = dumpTransform(host)
    else
        report.host = "nil (no session?)"
    end

    Bridge.write("probe.json", report)

    -- 人眼可读版
    local lines = { "AIPlayer probe @ " .. tostring(report.ts), "" }
    for group, list in pairs(report.found) do
        lines[#lines + 1] = "[" .. group .. "] " .. table.concat(list, ", ")
        if #report.missing[group] > 0 then
            lines[#lines + 1] = "        missing: " .. table.concat(report.missing[group], ", ")
        end
    end
    lines[#lines + 1] = ""
    lines[#lines + 1] = "transform components of host:"
    lines[#lines + 1] = tostring(report.transformDump)
    pcall(Ext.IO.SaveFile, "AIPlayer/probe.txt", table.concat(lines, "\n"))

    U.log("probe done. found=%d/%d groups",
        U.count(report.counts), U.count(Probe.candidates))
    return report
end

return Probe
