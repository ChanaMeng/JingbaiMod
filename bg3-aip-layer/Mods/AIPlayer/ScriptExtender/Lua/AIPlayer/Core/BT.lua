-- AIPlayer / Core/BT.lua
-- 极简行为树。状态用字符串,节点内部保存"当前跑到第几个子节点"。
-- 单线程 tick,所以闭包内的游标不需要加锁;整棵树的 reset 会递归清干净。

local BT = {}
BT.SUCCESS = "success"
BT.FAILURE = "failure"
BT.RUNNING = "running"

local function named(t, name)
    t.name = name or t.name or "node"
    return t
end

-- 顺序执行:全部成功才成功,任一失败则整段失败并复位
function BT.sequence(name, children)
    local n = { idx = 1 }
    function n.reset()
        n.idx = 1
        for _, c in ipairs(children) do if c.reset then c.reset() end end
    end
    function n.tick(ctx)
        while n.idx <= #children do
            local s = children[n.idx].tick(ctx)
            if s == BT.RUNNING then return s end
            if s == BT.FAILURE then n.reset(); return s end
            n.idx = n.idx + 1
        end
        n.reset()
        return BT.SUCCESS
    end
    return named(n, name)
end

-- 选择器:第一个不是 FAILURE 的结果返回;RUNNING 时记住停在哪
function BT.selector(name, children)
    local n = { idx = 1 }
    function n.reset()
        n.idx = 1
        for _, c in ipairs(children) do if c.reset then c.reset() end end
    end
    function n.tick(ctx)
        while n.idx <= #children do
            local s = children[n.idx].tick(ctx)
            if s == BT.RUNNING then return s end
            if s == BT.SUCCESS then n.reset(); return s end
            n.idx = n.idx + 1
        end
        n.reset()
        return BT.FAILURE
    end
    return named(n, name)
end

-- 并行:need = 需要几个成功
function BT.parallel(name, children, need)
    need = need or #children
    local n = {}
    function n.reset()
        for _, c in ipairs(children) do if c.reset then c.reset() end end
    end
    function n.tick(ctx)
        local ok, run = 0, 0
        for _, c in ipairs(children) do
            local s = c.tick(ctx)
            if s == BT.SUCCESS then ok = ok + 1
            elseif s == BT.RUNNING then run = run + 1 end
        end
        if ok >= need then n.reset(); return BT.SUCCESS end
        if ok + run == 0 then n.reset(); return BT.FAILURE end
        return BT.RUNNING
    end
    return named(n, name)
end

function BT.condition(name, fn)
    local n = {}
    function n.reset() end
    function n.tick(ctx)
        local ok, res = pcall(fn, ctx)
        if not ok then return BT.FAILURE end
        return res and BT.SUCCESS or BT.FAILURE
    end
    return named(n, name)
end

-- 动作:fn 返回 true/nil 视为成功/failure,返回 BT.RUNNING 表示跨帧
function BT.action(name, fn)
    local n = {}
    function n.reset() end
    function n.tick(ctx)
        local ok, res = pcall(fn, ctx)
        if not ok then
            ctx.lastError = tostring(res)
            return BT.FAILURE
        end
        if res == BT.RUNNING or res == BT.FAILURE or res == BT.SUCCESS then return res end
        if res == nil or res == false then return BT.FAILURE end
        return BT.SUCCESS
    end
    return named(n, name)
end

function BT.inverter(name, child)
    local n = {}
    function n.reset() if child.reset then child.reset() end end
    function n.tick(ctx)
        local s = child.tick(ctx)
        if s == BT.RUNNING then return s end
        return s == BT.SUCCESS and BT.FAILURE or BT.SUCCESS
    end
    return named(n, name)
end

-- 冷却:冷却期内直接 FAILURE,让选择器去走别的分支
function BT.cooldown(name, seconds, child)
    local n = { readyAt = 0 }
    function n.reset()
        if n.readyAt > 0 and Ext.Utils.MonotonicTime() >= n.readyAt then n.readyAt = 0 end
        if n.readyAt == 0 and child.reset then child.reset() end
    end
    function n.tick(ctx)
        local now = Ext.Utils.MonotonicTime()
        if now < n.readyAt then return BT.FAILURE end
        local s = child.tick(ctx)
        if s ~= BT.RUNNING then
            n.readyAt = now + seconds * 1000
            if child.reset then child.reset() end
        end
        return s
    end
    return named(n, name)
end

-- 超时:子节点 RUNNING 超过 seconds 就判失败并复位
function BT.timeout(name, seconds, child)
    local n = { startedAt = nil }
    function n.reset()
        n.startedAt = nil
        if child.reset then child.reset() end
    end
    function n.tick(ctx)
        if n.startedAt == nil then n.startedAt = Ext.Utils.MonotonicTime() end
        if Ext.Utils.MonotonicTime() - n.startedAt > seconds * 1000 then
            ctx.timedOut = name
            n.reset()
            return BT.FAILURE
        end
        local s = child.tick(ctx)
        if s ~= BT.RUNNING then n.reset() end
        return s
    end
    return named(n, name)
end

function BT.wait(name, seconds)
    local started = nil
    local n = {}
    function n.reset() started = nil end
    function n.tick()
        if started == nil then started = Ext.Utils.MonotonicTime() end
        if Ext.Utils.MonotonicTime() - started >= seconds * 1000 then
            started = nil
            return BT.SUCCESS
        end
        return BT.RUNNING
    end
    return named(n, name)
end

function BT.alwaysSuccess(name, child)
    local n = {}
    function n.reset() if child.reset then child.reset() end end
    function n.tick(ctx)
        local s = child.tick(ctx)
        if s == BT.FAILURE then return BT.SUCCESS end
        return s
    end
    return named(n, name)
end

-- 整棵树入口:异常捕获 + 把 this 暴露给动作
function BT.tick(tree, ctx)
    ctx.tree = tree.name
    local ok, res = pcall(tree.tick, ctx)
    if not ok then
        ctx.lastError = tostring(res)
        U_LOG_TREE_ERR(tree.name, res)
        if tree.reset then pcall(tree.reset) end
        return BT.FAILURE
    end
    return res
end

function U_LOG_TREE_ERR(name, err)
    if Ext and Ext.Utils and Ext.Utils.PrintError then
        pcall(Ext.Utils.PrintError, "[AIPlayer] tree '" .. tostring(name) .. "' error: " .. tostring(err))
    end
end

return BT
