# 找《博德之门3》的安装目录。
# 优先级: -Path / 环境变量 BG3_PATH > 注册表里的 Steam 库（含 libraryfolders.vdf 的其它库）
# 找不到就抛错,不猜。
function Find-BG3 {
    param([string]$Path = $env:BG3_PATH)

    if ($Path) {
        if (-not (Test-Path $Path)) { throw "BG3 路径不存在: $Path" }
        return (Resolve-Path $Path).Path
    }

    $libraries = New-Object System.Collections.Generic.List[string]
    $steam = (Get-ItemProperty 'HKCU:\Software\Valve\Steam' -ErrorAction SilentlyContinue).SteamPath
    if ($steam) {
        $steam = $steam -replace '/', '\'
        $libraries.Add($steam)
        $vdf = Join-Path $steam 'steamapps\libraryfolders.vdf'
        if (Test-Path $vdf) {
            foreach ($line in Get-Content $vdf) {
                if ($line -match '"path"\s+"(.+?)"') {
                    $libraries.Add(($matches[1] -replace '\\\\', '\'))
                }
            }
        }
    }

    foreach ($lib in $libraries) {
        $candidate = Join-Path $lib 'steamapps\common\Baldurs Gate 3'
        if (Test-Path $candidate) { return (Resolve-Path $candidate).Path }
    }

    throw "没找到游戏目录。用 -Game <路径> 或环境变量 BG3_PATH 指定。"
}
