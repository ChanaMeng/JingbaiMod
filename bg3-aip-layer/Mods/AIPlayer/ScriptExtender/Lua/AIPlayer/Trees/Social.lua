-- AIPlayer / Trees/Social.lua
-- 对话。三条硬规则:
--   1) 绝不断流: 没有选项就什么都不做,让引擎正常播(睡觉触发的剧情因此不受影响)
--   2) 绝不阻塞主线程: 决策在进程外,这里只轮询结果
--   3) 可见: 不跳台词、不删选项,只代替玩家点那一下
--
-- 风险最高的一环。选项文本与选择接口依赖版本,已做三级兜底:
--   Osiris 选择函数 → 客户端按键注入(1~9) → 一律选"无检定/最后一项"

local U = Ext.Require("AIPlayer/Core/Util.lua")
local BT = Ext.Require("AIPlayer/Core/BT.lua")
local A = Ext.Require("AIPlayer/World/Actuators.lua")

local S = {}

S.onDialogStarted = function(guid)
    S.active = guid
    S.startedAt = U.now()
    S.choice = nil
    S.options = nil
    U.log("dialog started: %s", tostring(guid))
end

S.onDialogEnded = function(guid)
    U.log("dialog ended: %s", tostring(guid))
    S.active = nil
    S.choice = nil
    S.options = nil
end

-- 选项来源之一:Osiris 侧若暴露了列表就拿,没有就交给 Python 从 UI/截图/按键侧处理
function S.getOptions()
    if S.options then return S.options end
    for _, name in ipairs({ "GetDialogOptions", "GetCurrentDialogOptions", "GetDialogChoices" }) do
        local fn = U.osi(name)
        if fn then
            local ok, res = pcall(fn)
            if ok and type(res) == "table" and #res > 0 then
                U.bindings.dialogOptions = name
                S.options = res
                return res
            end
        end
    end
    return nil
end

S.tree = BT.selector("social", {
    -- 注意: inDialog 必须是 handleChoice 的父节点,否则不在对话里也会去要选项
    BT.sequence("inDialog", {
        BT.condition("active", function() return S.active ~= nil end),
        BT.sequence("handleChoice", {
        BT.action("ask", function(ctx)
            if S.choice ~= nil then return true end
            local opts = S.getOptions()
            ctx.request("dialogue_choice", {
                dialog = S.active,
                options = opts or {},
                optionsSource = opts and "osiris" or "unknown",
                party = ctx.party,
            })
            return false
        end),
        BT.timeout("waitChoice", 45, BT.action("apply", function(ctx)
            if S.choice == nil then return BT.RUNNING end
            local ok, used = A.chooseDialog(S.choice)
            if not ok then
                -- 兜底 1: 客户端按键注入
                local injected = false
                if Ext.Input and Ext.Input.InjectKey then
                    injected = pcall(Ext.Input.InjectKey, tostring(S.choice))
                end
                if not injected then
                    ctx.raiseBlocker("dialog_select_unsupported")
                end
            end
            ctx.log(string.format("dialog choice %s via %s", tostring(S.choice), tostring(used)))
            S.choice = nil
            return true
        end)),
        }),
    }),
})

return S
