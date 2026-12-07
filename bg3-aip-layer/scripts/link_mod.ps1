# 把项目里的模组目录挂到游戏的 Data\Mods 下(免打包、改完重开档即生效)
# 用 junction 而不是 symlink: 不需要管理员权限
#
# 用法:
#   .\link_mod.ps1                                   # 自动找 Steam 里的 BG3
#   .\link_mod.ps1 -Game "D:\SteamLibrary\steamapps\common\Baldurs Gate 3"
#   $env:BG3_PATH = "..."; .\link_mod.ps1
param([string]$Game)
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'Find-BG3.ps1')
$Game = Find-BG3 -Path $Game

$src  = (Resolve-Path (Join-Path $PSScriptRoot '..\Mods\AIPlayer')).Path
$mods = Join-Path $Game 'Data\Mods'
$dst  = Join-Path $mods 'AIPlayer'

if (-not (Test-Path $src)) { throw "source not found: $src" }
if (-not (Test-Path $mods)) { New-Item -ItemType Directory -Path $mods | Out-Null }

if (Test-Path $dst) {
    $item = Get-Item $dst -Force
    if ($item.LinkType -eq 'Junction') {
        Write-Host "junction already exists: $dst"
    } else {
        throw "destination exists and is not a junction: $dst  (先手工确认后删除)"
    }
} else {
    New-Item -ItemType Junction -Path $dst -Target $src | Out-Null
    Write-Host "linked: $dst -> $src"
}

# 开发期建议打开的 SE 开关
$settings = Join-Path $Game 'bin\ScriptExtenderSettings.json'
if (-not (Test-Path $settings)) {
@'
{
  "CreateConsole": true,
  "LogRuntime": true,
  "EnableExtensions": true,
  "EnableAchievements": true,
  "SendCrashReports": false
}
'@ | Set-Content -Path $settings -Encoding utf8
    Write-Host "created: $settings"
} else {
    Write-Host "exists (未改动): $settings"
}

# DWrite.dll = Script Extender 本体
$dw = Join-Path $Game 'bin\DWrite.dll'
if (-not (Test-Path $dw)) {
    Write-Warning "bin\DWrite.dll 不存在 —— 还没装 Script Extender,模组不会被加载。"
    Write-Warning "下载: https://github.com/Norbyte/bg3se/releases  (解压 DWrite.dll 到 bin\)"
}

Write-Host ""
Write-Host "下一步: BG3 Mod Manager 里把 AIPlayer 加入 load order 并 Export。"
