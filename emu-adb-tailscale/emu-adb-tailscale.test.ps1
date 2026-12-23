# Runs against a fake adb, a fake tailscale and a fake adbd; no device needed.
# -Live user@host instead opens a real tunnel to that host on port 5599 and removes it.
param([string]$Live)
$ErrorActionPreference = 'Stop'

$tool = Join-Path $PSScriptRoot 'emu-adb-tailscale.cmd'
$temp = Join-Path ([IO.Path]::GetTempPath()) "emu adb test $PID"
[void](New-Item -ItemType Directory -Path $temp)
$script:failures = 0

function Assert-True([bool]$Condition, [string]$Name, [string]$Detail) {
    if ($Condition) { "ok    $Name" } else { $script:failures++; "FAIL  $Name`n      $Detail" }
}
function Invoke-Tool {
    $ErrorActionPreference = 'Continue'
    $text = (& $tool @args 2>&1 | ForEach-Object { "$_" }) -join "`n"
    [pscustomobject]@{ Code = $LASTEXITCODE; Text = $text }
}
function Set-Devices([string[]]$Lines) {
    Set-Content "$temp\devices.txt" (@('List of devices attached') + $Lines) -Encoding ASCII
}

# A minimal adbd that answers the CNXN handshake.
$listener = New-Object Net.Sockets.TcpListener ([Net.IPAddress]::Loopback), 0
$listener.Start()
$adbd = $listener.LocalEndpoint.Port
$console = $adbd - 1
$server = [PowerShell]::Create().AddScript({
    param($listener)
    while ($true) {
        try { $client = $listener.AcceptTcpClient() } catch { return }
        try {
            $stream = $client.GetStream()
            [void]$stream.Read((New-Object byte[] 1024), 0, 1024)
            $data = [Text.Encoding]::ASCII.GetBytes("device::ro.product.model=Pixel_7`0")
            $reply = [Text.Encoding]::ASCII.GetBytes('CNXN') + (New-Object byte[] 20) + $data
            $stream.Write($reply, 0, $reply.Length)
        } catch {} finally { $client.Close() }
    }
}).AddArgument($listener)
[void]$server.BeginInvoke()

Set-Content "$temp\adb.cmd" -Encoding ASCII @'
@echo off
echo %*>>"%FAKE_DIR%\adb.log"
if "%1"=="devices" type "%FAKE_DIR%\devices.txt"
if "%3"=="shell" echo Pixel_7
'@
Set-Content "$temp\tailscale.cmd" -Encoding ASCII @'
@echo off
echo %*>>"%FAKE_DIR%\tailscale.log"
if "%1"=="ip" echo 100.64.12.34
if "%1 %2"=="serve status" echo {"TCP":{"5599":{}}}
'@

$saved = @{}
$settings = @{
    FAKE_DIR = $temp; ADB = "$temp\adb.cmd"; EMU_ADB_TAILSCALE_BIN = "$temp\tailscale.cmd"
    EMU_ADB_STATE_DIR = "$temp\state"; EMU_ADB_SERIAL = $null; EMU_ADB_PORT = $null
    EMU_ADB_LOCAL_HOST = $null; EMU_ADB_LOCAL_PORT = $null; EMU_ADB_TUNNEL_TARGET = $null
    EMU_ADB_CONFIG = "$temp\config"
}
foreach ($name in $settings.Keys) {
    $saved[$name] = [Environment]::GetEnvironmentVariable($name)
    [Environment]::SetEnvironmentVariable($name, $settings[$name])
}

try {
    if (-not $Live) {
    Set-Devices "emulator-$console          device product:sdk model:Pixel_7"
    $r = Invoke-Tool --port 5599
    $log = Get-Content "$temp\tailscale.log" -Raw
    Assert-True ($r.Code -eq 0 -and $r.Text -match "emulator-$console \(Pixel_7\)" -and $r.Text -match 'adb connect 100\.64\.12\.34:5599') 'serve detects the emulator' $r.Text
    Assert-True ($log -match "--tcp=5599 tcp://127\.0\.0\.1:$adbd") 'serve forwards to the emulator adbd' $log
    Assert-True ((Get-Content "$temp\adb.log" -Raw) -notmatch 'tcpip|kill-server|connect') 'emulator adbd is never restarted' ''

    Set-Devices "127.0.0.1:$adbd    device", "emulator-$console    device"
    $r = Invoke-Tool --tunnel --status
    Assert-True ($r.Code -eq 1 -and $r.Text -match 'no tunnel target') 'missing target is explained' $r.Text
    Set-Content "$temp\config" '# comment', 'EMU_ADB_TUNNEL_TARGET=user@file-host' -Encoding ASCII
    $r = Invoke-Tool --tunnel --status
    Assert-True ($r.Code -eq 0 -and $r.Text -match "Device:      emulator-$console") 'duplicate transport is one device' $r.Text
    Assert-True ($r.Text -match 'down \(user@file-host port 5555\)') 'config file supplies the target' $r.Text

    $r = Invoke-Tool --tunnel user@cli-host --port=5601 --status
    Assert-True ($r.Text -match 'down \(user@cli-host port 5601\)') 'target and --port=N are parsed' $r.Text

    Set-Devices "emulator-$console    device", 'emulator-5600    device'
    $r = Invoke-Tool --port 5599
    Assert-True ($r.Code -eq 1 -and $r.Text -match 'pass --serial') 'two devices are refused' $r.Text
    $r = Invoke-Tool --serial "emulator-$console" --port 5599
    Assert-True ($r.Code -eq 0) '--serial chooses one' $r.Text

    Clear-Content "$temp\tailscale.log"
    $r = Invoke-Tool --serial emulator-5600 --port 5599
    Assert-True ($r.Code -eq 1 -and $r.Text -match 'did not answer an ADB handshake' -and -not (Get-Content "$temp\tailscale.log")) 'dead endpoint is not published' $r.Text

    Set-Devices 'emulator-5600    offline'
    $r = Invoke-Tool --tunnel
    Assert-True ($r.Code -eq 1 -and $r.Text -match 'emulator-5600 is offline') 'offline device is explained' $r.Text

    $r = Invoke-Tool --port abc
    Assert-True ($r.Code -eq 1) 'bad port is refused' $r.Text
    $r = Invoke-Tool --off --port 5599
    Assert-True ($r.Code -eq 0 -and (Get-Content "$temp\tailscale.log" -Raw) -match 'serve --tcp=5599 off') 'serve teardown' $r.Text
    }

    if ($Live) {
        Set-Devices "emulator-$console    device"
        $r = Invoke-Tool --tunnel $Live --port 5599
        Assert-True ($r.Code -eq 0 -and $r.Text -match 'verified: Pixel_7') 'live: remote host reaches this machine' $r.Text
        $r = Invoke-Tool --tunnel $Live --port 5599
        Assert-True ($r.Code -eq 0 -and $r.Text -match 'already running') 'live: second run reuses the tunnel' $r.Text
        $r = Invoke-Tool --tunnel $Live --port 5599 --status
        Assert-True ($r.Text -match 'Tunnel:      up') 'live: status is up' $r.Text
        $r = Invoke-Tool --tunnel $Live --port 5599 --off
        Assert-True ($r.Text -match 'Stopped tunnel') 'live: teardown' $r.Text
        $r = Invoke-Tool --tunnel $Live --port 5599 --status
        Assert-True ($r.Text -match 'Tunnel:      down') 'live: status is down' $r.Text
    }
} finally {
    if ($Live) { [void](Invoke-Tool --tunnel $Live --port 5599 --off) }
    foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
    $listener.Stop()
    Remove-Item -LiteralPath $temp -Recurse -Force
}
if ($script:failures) { "$script:failures failed"; exit 1 }
'all tests passed'
