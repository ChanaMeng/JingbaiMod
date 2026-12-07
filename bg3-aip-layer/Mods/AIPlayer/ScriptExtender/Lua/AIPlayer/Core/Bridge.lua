-- AIPlayer / Core/Bridge.lua
-- 进程间通信。SE 在 Windows 上没有对外 socket,所以用 Ext.IO 落盘 + 轮询。
-- 目录基准: %LOCALAPPDATA%\Larian Studios\Baldur's Gate 3\Script Extender\
-- 因此 DIR = "AIPlayer/" 会落到 ...\Script Extender\AIPlayer\

local U = Ext.Require("AIPlayer/Core/Util.lua")

local Bridge = {}
Bridge.DIR = "AIPlayer/"
Bridge.stateSeq = 0
Bridge.lastCmdSeq = 0
Bridge.errors = 0
Bridge.lastStateWrite = 0

local function join(name) return Bridge.DIR .. name end

function Bridge.encode(tbl)
    if not Ext.Json or not Ext.Json.Stringify then
        return nil, "Ext.Json unavailable"
    end
    local ok, s = pcall(Ext.Json.Stringify, tbl)
    if not ok then return nil, tostring(s) end
    return s
end

function Bridge.decode(str)
    if not Ext.Json or not Ext.Json.Parse then return nil end
    local ok, t = pcall(Ext.Json.Parse, str)
    if not ok then return nil end
    return t
end

function Bridge.write(name, tbl)
    local s, err = Bridge.encode(tbl)
    if not s then
        Bridge.errors = Bridge.errors + 1
        return false, err
    end
    local ok, res = pcall(Ext.IO.SaveFile, join(name), s)
    if not ok then
        Bridge.errors = Bridge.errors + 1
        return false, tostring(res)
    end
    return true
end

function Bridge.read(name)
    local ok, content = pcall(Ext.IO.LoadFile, join(name))
    if not ok or content == nil or content == "" then return nil end
    if type(content) ~= "string" then return nil end
    return Bridge.decode(content)
end

-- 追加写:SE 没有 append,只能读-改-写。只用于小文件(绑定表/事件流水)
function Bridge.appendLine(name, line)
    local ok, old = pcall(Ext.IO.LoadFile, join(name))
    if not ok or type(old) ~= "string" then old = "" end
    if #old > 65536 then old = string.sub(old, -32768) end
    pcall(Ext.IO.SaveFile, join(name), old .. line .. "\n")
end

-- 把命令队列取回来。seq 单调递增,重复读同一份不会重复执行
function Bridge.pumpCommands()
    local cmd = Bridge.read("cmd.json")
    if not cmd or type(cmd) ~= "table" then return {} end
    local seq = tonumber(cmd.seq) or 0
    if seq <= Bridge.lastCmdSeq then return {} end
    Bridge.lastCmdSeq = seq
    local list = cmd.cmds or cmd.commands or {}
    if type(list) ~= "table" then return {} end
    return list
end

function Bridge.writeState(state)
    Bridge.stateSeq = Bridge.stateSeq + 1
    state.seq = Bridge.stateSeq
    state.ts = U.now()
    Bridge.lastStateWrite = state.ts
    local ok, err = Bridge.write("state.json", state)
    if not ok then
        -- 只在第一次失败时刷屏,之后静默
        if Bridge.errors == 1 then U.warn("state write failed: %s", tostring(err)) end
    end
    return ok
end

function Bridge.writeAck(results)
    Bridge.write("ack.json", { lastCmdSeq = Bridge.lastCmdSeq, results = results or {} })
end

function Bridge.alive() return true end

return Bridge
