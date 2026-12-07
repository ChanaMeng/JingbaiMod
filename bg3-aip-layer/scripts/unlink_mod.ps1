# 断开 Data\Mods\AIPlayer 的 junction(只删链接,不删源码)
# 用法: .\unlink_mod.ps1 [-Game <游戏目录>]
param([string]$Game)
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'Find-BG3.ps1')
$Game = Find-BG3 -Path $Game

$dst = Join-Path $Game 'Data\Mods\AIPlayer'

if (-not (Test-Path $dst)) { Write-Host "nothing to unlink"; exit 0 }
$item = Get-Item $dst -Force
if ($item.LinkType -ne 'Junction') { throw "not a junction, refuse to touch: $dst" }
# 删 junction 本身不会动目标目录内容
[System.IO.Directory]::Delete($dst, $false)
Write-Host "unlinked: $dst"
