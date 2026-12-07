-- AIPlayer / Init.lua
-- 入口。装配模块 / 挂事件 / 注册控制台命令 / 起 200ms 循环。
-- 所有注册都在 pcall 里,某个事件签名对不上不影响其他功能。

local U = Ext.Require("AIPlayer/Core/Util.lua")
local Bridge = Ext.Require("AIPlayer/Core/Bridge.lua")
local Scheduler = Ext.Require("AIPlayer/Core/Scheduler.lua")
local Ctrl = Ext.Require("AIPlayer/Core/Controller.lua")
local Macro = Ext.Require("AIPlayer/Core/Macro.lua")
local Idle = Ext.Require("AIPlayer/Idle.lua")
local Social = Ext.Require("AIPlayer/Trees/Social.lua")

local M = { started = false }

-- ---------- 事件 ----------

local function listen(event, arity, mode, fn)
    local ok, err = pcall(function()
        Ext.Osiris.RegisterListener(event, arity, mode, fn)
    end)
    if not ok then U.warn("listener %s failed: %s", event, tostring(err)) end
end

local function registerEvents()
    listen("DialogStarted", 1, "after", function(guid)
        pcall(Social.onDialogStarted, guid)
    end)
    listen("DialogEnded", 1, "after", function(guid)
        pcall(Social.onDialogEnded, guid)
    end)
    listen("DialogCancelled", 1, "after", function(guid)
        pcall(Social.onDialogEnded, guid)
    end)
    listen("CombatStarted", 1, "after", function()
        Scheduler.bb.plan = nil
        Scheduler.bb.stepIndex = 0
        U.log("combat started")
    end)
    listen("CombatEnded", 1, "after", function()
        Scheduler.bb.plan = nil
        Scheduler.bb.stepIndex = 0
        Scheduler.clearBlocker("stuck")
        U.log("combat ended")
    end)
    listen("LongRestStarted", 1, "after", function()
        -- 长休时剧情会照常播,AI 不插手,只是别在这时候乱跑
        pcall(Macro.abort, "long_rest")
        U.log("long rest started (AI 待命)")
    end)
    listen("LevelLoaded", 1, "after", function()
        Scheduler.blacklisted = {}
        Macro.sharedBlacklist = Scheduler.blacklisted
        pcall(Macro.abort, "level_change")
        U.log("level loaded, blacklist cleared")
    end)
end

-- ---------- 循环 ----------

local function scheduleNext()
    local ok = pcall(Ext.Timer.WaitFor, Scheduler.cfg.tickMs, function()
        local good, err = pcall(Scheduler.tick)
        if not good then U.warn("tick error: %s", tostring(err)) end
        scheduleNext()
    end)
    if not ok then
        pcall(Ext.Timer.Register, Scheduler.cfg.tickMs, function()
            pcall(Scheduler.tick)
        end)
    end
end

-- ---------- 控制台 ----------

local function argText(args)
    local raw = ""
    if type(args) == "table" then raw = table.concat(args, " ")
    elseif args ~= nil then raw = tostring(args) end
    return (string.gsub(raw, "^%s+", ""))
end

-- "12,-3" -> pos; 其它 -> name
local function parseTarget(raw)
    local x, z = string.match(raw, "^(-?%d+%.?%d*)%s*,%s*(-?%d+%.?%d*)$")
    if x then return { kind = "pos", x = tonumber(x), y = 0, z = tonumber(z) } end
    return { kind = "name", name = raw }
end

function M.start()
    if M.started then return end
    M.started = true
    registerEvents()

    local commands = {
        aion = function() Scheduler.setEnabled(true, "console"); return "AI ON" end,
        aioff = function() Scheduler.setEnabled(false, "console"); return "AI OFF" end,

        aistatus = function()
            local c = Ctrl.describe()
            local m = Macro.describe()
            return string.format("enabled=%s actor=%s mode=%s macro=%s idle=%s",
                tostring(Scheduler.cfg.enabled), tostring(c.name or "-"),
                tostring(Scheduler.modeName), tostring(m.name or "-"),
                tostring(Idle.mode))
        end,

        aiprobe = function()
            local ok, err = pcall(function()
                Ext.Require("AIPlayer/Probe.lua").run()
            end)
            return ok and "probe written" or ("probe failed: " .. tostring(err))
        end,

        -- !aibind Shadow    接管某个角色
        -- !aibind           看当前接管谁
        aibind = function(cmd, args)
            local raw = argText(args)
            if raw == "" then
                local c = Ctrl.describe()
                if not c.bound then return "未绑定(会自动挑一个队友)" end
                return string.format("当前接管 %s (%s) by %s", tostring(c.name), tostring(c.actor), tostring(c.by))
            end
            local guid, name = Ctrl.bind(raw, "console")
            if not guid then return "failed: " .. tostring(name) end
            return "bound to " .. tostring(name)
        end,

        -- !aichat 你在干嘛     跟 AI 说话(会转给进程外的模型)
        aichat = function(cmd, args)
            local text = argText(args)
            if text == "" then return "usage: !aichat <你想说的话>" end
            Scheduler.request("chat", { text = text, from = "console" })
            return "已发送: " .. text
        end,

        -- !aim loot                    开最近的箱子
        -- !aim goto 12,-3              走到坐标
        -- !aim goto 箱子               走到名字匹配的
        -- !aim sweep radius=15         扫荡附近
        -- !aim follow                  跟上玩家
        -- !aim say 等我一下             角色在游戏里说话
        aim = function(cmd, args)
            local raw = argText(args)
            if raw == "" then
                local names = {}
                for _, d in ipairs(Macro.names()) do names[#names + 1] = d.name end
                return "可用: " .. table.concat(names, " / ")
            end
            local name, rest = string.match(raw, "^(%S+)%s*(.*)$")
            local a = {}
            if rest and rest ~= "" then
                if name == "goto" or name == "sweep" and rest:find(",") then
                    a.target = parseTarget(rest)
                elseif rest:find("=") then
                    for k, v in string.gmatch(rest, "(%w+)=(%S+)") do
                        a[k] = tonumber(v) or v
                    end
                else
                    a.target = rest
                    a.text = rest
                end
            end
            local ok, err = Macro.start(name, a)
            return ok and ("执行 " .. name) or ("失败: " .. tostring(err))
        end,

        aimacros = function()
            local out = {}
            for _, d in ipairs(Macro.names()) do
                out[#out + 1] = string.format("%s - %s", d.name, tostring(d.desc))
            end
            table.sort(out)
            return table.concat(out, "\n")
        end,

        -- !aiidle off   关掉"顺手开箱",变成纯跟随
        aiidle = function(cmd, args)
            local raw = string.lower(argText(args))
            if raw == "off" then Idle.cfg.autoLoot = false; return "autoLoot OFF (只跟随)" end
            if raw == "on" then Idle.cfg.autoLoot = true; return "autoLoot ON" end
            return string.format("autoLoot=%s followRadius=%s", tostring(Idle.cfg.autoLoot), tostring(Idle.cfg.followRadius))
        end,

        aigo = function(cmd, args)
            local raw = argText(args)
            if raw == "" then return "usage: !aigo x,z | !aigo <name>" end
            local goal, err = Scheduler.setGoal(parseTarget(raw), { source = "console" })
            if not goal then return "failed: " .. tostring(err) end
            return "going to " .. tostring(goal.label)
        end,

        aistop = function()
            return Scheduler.cancelGoal("console") and "片段已取消" or "当前没有片段在跑"
        end,

        aiwhere = function()
            local w = Scheduler.lastWorld
            if not w then return "no snapshot yet" end
            local bits = { string.format("pos=(%.1f,%.1f)",
                w.pos and w.pos.x or 0, w.pos and w.pos.z or 0) }
            for _, k in ipairs({ "containers", "mounds", "items", "npcs" }) do
                bits[#bits + 1] = string.format("%s=%d", k, #(w[k] or {}))
            end
            return table.concat(bits, " ")
        end,

        aidbg = function()
            local ok, err = pcall(function()
                Ext.Utils.Print(Ext.Dump(Scheduler.lastWorld or {}))
            end)
            return ok and "dumped" or tostring(err)
        end,
    }

    for name, fn in pairs(commands) do
        pcall(function()
            Ext.RegisterConsoleCommand(name, function(cmd, args, argCount)
                local ok, res = pcall(fn, cmd, args, argCount)
                U.log("[cmd] %s -> %s", name, tostring(res))
            end)
        end)
    end

    scheduleNext()

    local ok = pcall(function()
        Ext.Events.SessionLoaded:Subscribe(function()
            Scheduler.blacklisted = {}
            Macro.sharedBlacklist = Scheduler.blacklisted
            Scheduler.counters = { opened = 0, dug = 0, picked = 0, moved = 0, macros = 0 }
            Scheduler.goalHistory = {}
            Idle.reset()
            U.log("session loaded")
        end)
    end)
    if not ok then U.warn("SessionLoaded hook failed") end

    U.log("AIPlayer %s ready. !aibind / !aichat / !aim / !aistatus", U.VERSION)
end

M.start()

return M
