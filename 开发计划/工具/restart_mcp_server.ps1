# 重启游戏识别服务（MCP，端口 23001）：先关掉正在运行的，再开一个新窗口启动，等端口监听再返回。
# 用途：改了插件代码或一条龙设置后，识别服务要重启才读得到。Claude 可以自己跑这个脚本，不用麻烦用户。
# 用法：powershell -NoProfile -ExecutionPolicy Bypass -File 开发计划\工具\restart_mcp_server.ps1
# 本文件必须带 BOM 保存：Windows PowerShell 5.1 会把不带 BOM 的 UTF-8 按 GBK 读，中文会乱码。

$ErrorActionPreference = 'Stop'
$toolDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$startCmd = Join-Path $toolDir 'start_mcp_server.cmd'

# 1. 关掉旧的：python / uv 服务进程，以及运行启动脚本的 cmd 窗口（脚本末尾有 pause，不关会一直挂着）
$old = Get-CimInstance Win32_Process | Where-Object {
    $_.CommandLine -and (
        $_.CommandLine -match 'zzz_od\.backend\.entry\.server' -or
        $_.CommandLine -match 'start_mcp_server\.cmd'
    )
}
foreach ($p in $old) {
    try { Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop } catch { }
}
if ($old) { Write-Output "已关闭旧的识别服务进程 $($old.Count) 个" }

# 等端口释放
for ($i = 0; $i -lt 20; $i++) {
    if (-not (Get-NetTCPConnection -LocalPort 23001 -State Listen -ErrorAction SilentlyContinue)) { break }
    Start-Sleep -Milliseconds 500
}

# 2. 开新窗口启动（和双击启动脚本一样）
Start-Process -FilePath 'cmd.exe' -ArgumentList '/c', "`"$startCmd`"" -WindowStyle Minimized
Write-Output '已启动新的识别服务，等待端口 23001 ...'

# 3. 等端口监听，最多 120 秒
for ($i = 0; $i -lt 120; $i++) {
    if (Get-NetTCPConnection -LocalPort 23001 -State Listen -ErrorAction SilentlyContinue) {
        Write-Output "识别服务已就绪（用时约 $i 秒）"
        exit 0
    }
    Start-Sleep -Seconds 1
}
Write-Output '等了 120 秒端口还没监听，请看识别服务窗口里的报错'
exit 1
