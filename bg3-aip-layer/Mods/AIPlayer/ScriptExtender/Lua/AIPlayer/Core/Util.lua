-- AIPlayer / Core/Util.lua
-- 只放无状态工具。所有可能不存在的引擎调用都在这里做 pcall 隔离。

local U = {}

U.VERSION = "0.1.0"

-- 日志环:同时进控制台和状态文件,进程外能看到最近 200 条
local MAX_LOG = 200
U.logs = {}

local function fmt(fmtstr, ...)
    if select("#", ...) == 0 then return tostring(fmtstr) end
    local ok, s = pcall(string.format, fmtstr, ...)
    return ok and s or tostring(fmtstr)
end

function U.log(fmtstr, ...)
    local msg = "[AIPlayer] " .. fmt(fmtstr, ...)
    U.logs[#U.logs + 1] = msg
    if #U.logs > MAX_LOG then table.remove(U.logs, 1) end
    pcall(Ext.Utils.Print, msg)
    return msg
end

function U.warn(fmtstr, ...)
    local msg = "[AIPlayer][warn] " .. fmt(fmtstr, ...)
    U.logs[#U.logs + 1] = msg
    if #U.logs > MAX_LOG then table.remove(U.logs, 1) end
    pcall(Ext.Utils.PrintWarning, msg)
    return msg
end

-- 安全调用:引擎没有这个函数时返回 nil 而不是炸掉整棵树
function U.safe(fn, ...)
    if fn == nil then return false, "nil function" end
    local ok, res = pcall(fn, ...)
    if ok then return true, res end
    return false, tostring(res)
end

-- Osi 在 SE 里是代理表,rawget 不保证可用,统一走 pcall 索引
function U.osi(name)
    local ok, fn = pcall(function() return Osi[name] end)
    if ok and type(fn) == "function" then return fn end
    return nil
end

function U.exists(name)
    return U.osi(name) ~= nil
end

-- 依次尝试一组候选函数名,第一个成功返回非 nil 的胜出并记住
U.resolved = {}
U.bindings = {}

function U.firstWorking(key, candidates, ...)
    if U.resolved[key] then
        local ok, res = pcall(U.resolved[key], ...)
        if ok and res ~= nil then return res, key end
    end
    for _, c in ipairs(candidates) do
        local fn = U.osi(c)
        if fn then
            local ok, res = pcall(fn, ...)
            if ok and res ~= nil then
                U.resolved[key] = fn
                U.bindings[key] = c
                U.log("bind %s -> Osi.%s", key, c)
                return res, key
            end
        end
    end
    return nil
end

-- ---------- 向量 ----------
function U.v(x, y, z) return { x = x, y = y, z = z } end

function U.dist(a, b)
    if not a or not b then return math.huge end
    local dx, dy, dz = a.x - b.x, a.y - b.y, a.z - b.z
    return math.sqrt(dx * dx + dy * dy + dz * dz)
end

function U.dist2d(a, b)
    if not a or not b then return math.huge end
    local dx, dz = a.x - b.x, a.z - b.z
    return math.sqrt(dx * dx + dz * dz)
end

function U.mid(a, b)
    return U.v((a.x + b.x) / 2, (a.y + b.y) / 2, (a.z + b.z) / 2)
end

function U.round(n, places)
    local m = 10 ^ (places or 0)
    return math.floor(n * m + 0.5) / m
end

function U.now() return Ext.Utils.MonotonicTime() end

function U.count(t)
    local n = 0
    for _ in pairs(t) do n = n + 1 end
    return n
end

function U.contains(str, needle)
    if not str or not needle then return false end
    return string.find(string.lower(str), string.lower(needle), 1, true) ~= nil
end

return U
