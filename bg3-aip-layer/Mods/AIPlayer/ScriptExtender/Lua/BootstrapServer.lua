-- AIPlayer / server bootstrap
-- Script Extender 从这里进入，之后所有逻辑在 Ext.Require 的模块里。

local ok, err = pcall(function()
    Ext.Require("AIPlayer/Init.lua")
end)

if not ok then
    Ext.Utils.PrintError("[AIPlayer] bootstrap failed: " .. tostring(err))
end
