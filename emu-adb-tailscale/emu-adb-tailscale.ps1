# Windows port of the WSL emu-adb-tailscale script. Works in Windows PowerShell 5.1.
# Arguments are parsed from $args so the --flags match the Linux version.
$ErrorActionPreference = 'Stop'

# Per-machine settings (such as the tunnel target) live outside the repo, as
# EMU_ADB_NAME=value lines. The environment wins over the file.
$configFile = [Environment]::GetEnvironmentVariable('EMU_ADB_CONFIG')
if (-not $configFile) { $configFile = Join-Path $HOME '.config\emu-adb-tailscale\config' }
$config = @{}
if (Test-Path -LiteralPath $configFile) {
    foreach ($line in Get-Content -LiteralPath $configFile -Encoding UTF8) {
        if ($line -cmatch '^(EMU_ADB_[A-Z_]+)=(.*)$') { $config[$Matches[1]] = $Matches[2] }
    }
}

function Get-Setting([string]$Name, [string]$Default) {
    $value = [Environment]::GetEnvironmentVariable($Name)
    if (-not $value) { $value = $config[$Name] }
    if ($value) { $value } else { $Default }
}

$script:AdbBin       = Get-Setting 'ADB' ''
$script:Serial       = Get-Setting 'EMU_ADB_SERIAL' ''
$script:Port         = Get-Setting 'EMU_ADB_PORT' '5555'
$script:LocalHost    = Get-Setting 'EMU_ADB_LOCAL_HOST' ''
$script:LocalPort    = Get-Setting 'EMU_ADB_LOCAL_PORT' ''
$script:TailscaleBin = Get-Setting 'EMU_ADB_TAILSCALE_BIN' ''
$script:SshBin       = Get-Setting 'EMU_ADB_SSH_BIN' 'ssh.exe'
$script:TunnelTarget = Get-Setting 'EMU_ADB_TUNNEL_TARGET' ''
$script:TunnelKey    = Get-Setting 'EMU_ADB_TUNNEL_KEY' (Join-Path $HOME '.ssh\hoster')
$script:StateDir     = Get-Setting 'EMU_ADB_STATE_DIR' (Join-Path $HOME '.local\state\emu-adb-tailscale')
$mode = 'serve'
$action = 'up'
$verify = $true

$usage = @'
Usage: emu-adb-tailscale [--tunnel [user@host]] [--serial SERIAL] [--port 5555]
                         [--off] [--status]

Publish the Android device running on this Windows machine so another machine
can `adb connect` to it. WSL is not needed. The device is auto-detected; pass
--serial only when more than one is attached.

Modes:
  --tunnel [user@host]  Reverse SSH tunnel over Tailscale. Forwards PORT on the
                        remote host's loopback to this machine's adbd. Target
                        defaults to EMU_ADB_TUNNEL_TARGET, the key to
                        ~\.ssh\hoster.
  (default)             Tailscale Serve. Publishes on the tailnet at PORT for
                        peers that can route to this machine.

Options:
  -s, --serial SERIAL   device serial (default: the one ready device)
  -p, --port PORT       port to publish on (default 5555)
      --local-host H    override the detected local adbd host
      --local-port N    override the detected local adbd port
      --key PATH        ssh key for --tunnel (default ~\.ssh\hoster)
      --off             tear down the serve config or tunnel, then exit
      --status          show the detected device and current exposure
      --no-verify       skip the ADB handshake checks
  -h, --help            this text

Environment: ADB, EMU_ADB_SERIAL, EMU_ADB_PORT, EMU_ADB_LOCAL_HOST,
             EMU_ADB_LOCAL_PORT, EMU_ADB_TAILSCALE_BIN, EMU_ADB_SSH_BIN,
             EMU_ADB_TUNNEL_TARGET, EMU_ADB_TUNNEL_KEY, EMU_ADB_STATE_DIR,
             EMU_ADB_CONFIG
Config file: ~\.config\emu-adb-tailscale\config, with the EMU_ADB_* names above
             as NAME=value lines. The environment wins over the file.
'@

function Stop-WithError([string]$Message) {
    [Console]::Error.WriteLine("emu-adb-tailscale: $Message")
    exit 1
}

function Write-Note([string]$Message) {
    [Console]::Error.WriteLine("emu-adb-tailscale: $Message")
}

# Under 'Stop', PowerShell 5.1 turns native stderr into a terminating error.
function Invoke-Native([string]$Exe, [string[]]$Arguments) {
    $ErrorActionPreference = 'Continue'
    $lines = & $Exe @Arguments 2>&1 | ForEach-Object {
        if ($_ -is [System.Management.Automation.ErrorRecord]) { $_.Exception.Message } else { "$_" }
    }
    [pscustomobject]@{ Code = $LASTEXITCODE; Lines = @($lines); Text = (@($lines) -join "`n").Trim() }
}

# --- arguments --------------------------------------------------------------

$queue = New-Object System.Collections.Generic.List[string]
foreach ($a in $args) {
    if ("$a" -match '^(--[a-z-]+)=(.*)$') { $queue.Add($Matches[1]); $queue.Add($Matches[2]) }
    else { $queue.Add("$a") }
}
$script:ArgIndex = 0
function Read-Value([string]$Flag) {
    $script:ArgIndex++
    if ($script:ArgIndex -ge $queue.Count -or -not $queue[$script:ArgIndex]) { Stop-WithError "$Flag needs a value" }
    $queue[$script:ArgIndex]
}
while ($script:ArgIndex -lt $queue.Count) {
    $flag = $queue[$script:ArgIndex]
    switch -CaseSensitive ($flag) {
        { $_ -in '--serial', '-s' } { $script:Serial = Read-Value $flag; break }
        { $_ -in '--port', '-p' }   { $script:Port = Read-Value $flag; break }
        '--local-host' { $script:LocalHost = Read-Value $flag; break }
        '--local-port' { $script:LocalPort = Read-Value $flag; break }
        '--key'        { $script:TunnelKey = Read-Value $flag; break }
        '--tunnel' {
            $mode = 'tunnel'
            $next = $script:ArgIndex + 1
            if ($next -lt $queue.Count -and $queue[$next] -notlike '-*') { $script:TunnelTarget = Read-Value $flag }
            break
        }
        '--serve'     { $mode = 'serve'; break }
        '--off'       { $action = 'off'; break }
        '--status'    { $action = 'status'; break }
        '--no-verify' { $verify = $false; break }
        { $_ -in '--help', '-h' } { Write-Output $usage; exit 0 }
        default { Stop-WithError "unknown argument: $flag" }
    }
    $script:ArgIndex++
}

function Assert-Port([string]$Label, [string]$Value) {
    $n = 0
    if ($Value -notmatch '^\d+$' -or -not [int]::TryParse($Value, [ref]$n) -or $n -lt 1 -or $n -gt 65535) {
        Stop-WithError "$Label must be a number from 1 to 65535: $Value"
    }
}
Assert-Port 'port' $Port
if ($LocalPort) { Assert-Port 'local port' $LocalPort }
if ($mode -eq 'tunnel') {
    if (-not $TunnelTarget) { Stop-WithError "no tunnel target; pass --tunnel user@host or set EMU_ADB_TUNNEL_TARGET in $configFile" }
    if ($TunnelTarget -notmatch '^[A-Za-z0-9_][A-Za-z0-9_.@:-]*$') { Stop-WithError "invalid tunnel target: $TunnelTarget" }
}

# --- ADB handshake ----------------------------------------------------------

# Returns the model, 'ok' or 'auth'. Throws when the endpoint does not speak ADB.
function Test-AdbEndpoint([string]$HostName, [int]$PortNumber) {
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        if (-not $client.ConnectAsync($HostName, $PortNumber).Wait(6000)) { throw 'connection timed out' }
        $stream = $client.GetStream()
        $stream.ReadTimeout = 6000
        $data = [Text.Encoding]::ASCII.GetBytes("host::emu-adb-tailscale`0")
        $sum = 0
        foreach ($b in $data) { $sum += $b }
        $cnxn = [BitConverter]::ToUInt32([Text.Encoding]::ASCII.GetBytes('CNXN'), 0)
        $frame = New-Object System.Collections.Generic.List[byte]
        foreach ($word in @($cnxn, 0x01000000, 262144, $data.Length, $sum, ($cnxn -bxor [uint32]::MaxValue))) {
            $frame.AddRange([BitConverter]::GetBytes([uint32]$word))
        }
        $frame.AddRange([byte[]]$data)
        $stream.Write($frame.ToArray(), 0, $frame.Count)
        $buffer = New-Object byte[] 1024
        $read = $stream.Read($buffer, 0, $buffer.Length)
        $command = [Text.Encoding]::ASCII.GetString($buffer, 0, [Math]::Min(4, $read))
        if ($command -eq 'AUTH') { return 'auth' }
        if ($command -ne 'CNXN') { throw "unexpected reply: '$command'" }
        if ($read -gt 24 -and [Text.Encoding]::UTF8.GetString($buffer, 24, $read - 24) -match 'ro\.product\.model=([^;\0]+)') {
            return $Matches[1]
        }
        return 'ok'
    } finally { $client.Close() }
}

$remoteProbe = @'
import re, socket, struct, sys
port = int(sys.argv[1])
def frame(cmd, a, b, data):
    c = int.from_bytes(cmd, 'little')
    return struct.pack('<6I', c, a, b, len(data), sum(data) & 0xFFFFFFFF, c ^ 0xFFFFFFFF) + data
try:
    s = socket.create_connection(('127.0.0.1', port), 6)
    s.settimeout(6)
    s.sendall(frame(b'CNXN', 0x01000000, 262144, b'host::emu-adb-tailscale\x00'))
    r = s.recv(1024)
except OSError as e:
    sys.exit('no adb response: %s' % e)
if r[:4] == b'AUTH':
    print('auth')
elif r[:4] == b'CNXN':
    m = re.search('ro[.]product[.]model=([^;\x00]+)', r[24:].decode('utf-8', 'replace'))
    print(m.group(1) if m else 'ok')
else:
    sys.exit('unexpected reply: %r' % r[:4])
'@

function Test-RemoteEndpoint {
    # Base64 avoids quoting differences between PowerShell, ssh and the remote shell.
    $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($remoteProbe -replace "`r", '')))
    Invoke-Native $SshBin @('-n', '-i', $TunnelKey, '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=10',
        '-o', 'StrictHostKeyChecking=accept-new', $TunnelTarget,
        "echo $encoded | base64 -d | python3 - $Port")
}

# --- tunnel helpers ---------------------------------------------------------

$tunnelName = 'tunnel-{0}-{1}' -f ($TunnelTarget -replace '[^A-Za-z0-9._-]', '_'), $Port
$pidFile = Join-Path $StateDir "$tunnelName.pid"
$logFile = Join-Path $StateDir "$tunnelName.log"

# The recorded process, but only if it is still our ssh (pids get recycled).
function Get-Tunnel {
    if (-not (Test-Path -LiteralPath $pidFile)) { return }
    $id = "$(Get-Content -LiteralPath $pidFile -TotalCount 1)".Trim()
    if ($id -notmatch '^\d+$') { return }
    $process = Get-CimInstance Win32_Process -Filter "ProcessId=$id"
    if ($process -and $process.Name -eq 'ssh.exe' -and
        $process.CommandLine -match "-R ${Port}:" -and
        $process.CommandLine.TrimEnd().EndsWith(" $TunnelTarget")) { $process }
}

function Stop-Tunnel {
    $process = Get-Tunnel
    if ($process) { Stop-Process -Id $process.ProcessId -Force -Confirm:$false }
    if (Test-Path -LiteralPath $pidFile) { Remove-Item -LiteralPath $pidFile -Force }
    [bool]$process
}

function Get-TunnelLog {
    if (Test-Path -LiteralPath $logFile) { (@(Get-Content -LiteralPath $logFile -Tail 5) -join ' ').Trim() }
}

function Resolve-Tailscale {
    if ($TailscaleBin) { return $TailscaleBin }
    $found = Get-Command tailscale.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($found) { return $found.Source }
    $default = Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'
    if (Test-Path -LiteralPath $default) { return $default }
    Stop-WithError 'tailscale.exe not found; set EMU_ADB_TAILSCALE_BIN'
}

# --- teardown ---------------------------------------------------------------

if ($action -eq 'off') {
    if ($mode -eq 'tunnel') {
        if (Stop-Tunnel) { "Stopped tunnel to $TunnelTarget (port $Port)" }
        else { "No tunnel to $TunnelTarget on port $Port was running" }
    } else {
        $result = Invoke-Native (Resolve-Tailscale) @('serve', "--tcp=$Port", 'off')
        if ($result.Code -ne 0) { Stop-WithError "could not remove serve config for port ${Port}: $($result.Text)" }
        "Removed tailnet exposure on port $Port"
    }
    exit 0
}

# --- device discovery -------------------------------------------------------

if (-not $AdbBin) {
    $found = Get-Command adb.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    $sdkAdb = Join-Path $env:LOCALAPPDATA 'Android\Sdk\platform-tools\adb.exe'
    if ($found) { $AdbBin = $found.Source }
    elseif (Test-Path -LiteralPath $sdkAdb) { $AdbBin = $sdkAdb }
    else { Stop-WithError 'adb.exe not found; install platform-tools or set ADB' }
}

# Emulator console port N means adbd is on loopback port N+1. A host:port serial
# is already an endpoint. Anything else is USB.
function Get-Endpoint([string]$Name) {
    if ($Name -match '^emulator-(\d+)$') { return "127.0.0.1:$([int]$Matches[1] + 1)" }
    if ($Name -match '^.+:\d+$') { return $Name }
    'usb'
}

$listed = @((Invoke-Native $AdbBin @('devices', '-l')).Lines | Where-Object { $_ -match '^(\S+)\s+(device|offline|unauthorized)\b' } |
    ForEach-Object { [pscustomobject]@{ Serial = $Matches[1]; State = $Matches[2] } })
# Emulator entries first, so a duplicate 127.0.0.1 transport is named by its emulator serial.
$ready = @($listed | Where-Object State -eq 'device' | Sort-Object { $_.Serial -notlike 'emulator-*' } | ForEach-Object Serial)

if ($Serial) {
    if ($ready -notcontains $Serial) { Stop-WithError "adb does not report $Serial as ready" }
} else {
    if (-not $ready) {
        $seen = ($listed | ForEach-Object { "$($_.Serial) is $($_.State)" }) -join ', '
        if ($seen) { Stop-WithError "no ready Android device ($seen)" }
        Stop-WithError 'no ready Android device; check `adb devices`'
    }
    $endpoints = @{}
    $unique = @(foreach ($name in $ready) {
        $ep = Get-Endpoint $name
        if ($ep -eq 'usb') { $name }
        elseif (-not $endpoints.ContainsKey($ep)) { $endpoints[$ep] = $true; $name }
    })
    if ($unique.Count -gt 1) {
        Write-Note "more than one device is ready: $($unique -join ' ')"
        Stop-WithError 'pass --serial to choose one'
    }
    $Serial = $unique[0]
}

$model = (Invoke-Native $AdbBin @('-s', $Serial, 'shell', 'getprop', 'ro.product.model')).Text
$deviceLine = if ($model) { "$Serial ($model)" } else { $Serial }
$endpoint = Get-Endpoint $Serial

if ($endpoint -eq 'usb' -and -not $LocalHost) {
    if ($action -eq 'status') {
        # Status must not change the device, so leave adb tcpip to a real run.
        $endpoint = $null
    } else {
        Write-Note "$Serial is attached over USB; enabling adb tcpip $Port on the device"
        $result = Invoke-Native $AdbBin @('-s', $Serial, 'tcpip', $Port)
        if ($result.Code -ne 0) { Stop-WithError "adb tcpip failed for ${Serial}: $($result.Text)" }
        [void](Invoke-Native $AdbBin @('-s', $Serial, 'wait-for-usb-device'))
        Start-Sleep -Seconds 2
        $addresses = @((Invoke-Native $AdbBin @('-s', $Serial, 'shell', 'ip', '-f', 'inet', '-o', 'addr', 'show')).Lines |
            Where-Object { $_ -match '^\d+:\s+(\S+)\s+inet\s+([\d.]+)' -and $Matches[1] -ne 'lo' } |
            ForEach-Object { [pscustomobject]@{ Interface = $Matches[1]; Address = $Matches[2] } } |
            Sort-Object { $_.Interface -notlike 'wlan*' })
        if (-not $addresses) { Stop-WithError "could not determine the device's IP address; connect it to Wi-Fi or pass --local-host" }
        $endpoint = "$($addresses[0].Address):$Port"
    }
}

if ($endpoint) {
    if ($endpoint -eq 'usb') { $endpoint = "${LocalHost}:$Port" }
    $split = $endpoint.LastIndexOf(':')
    $targetHost = if ($LocalHost) { $LocalHost } else { $endpoint.Substring(0, $split) }
    $targetPort = if ($LocalPort) { $LocalPort } else { $endpoint.Substring($split + 1) }
    if ($targetHost -eq 'localhost') { $targetHost = '127.0.0.1' }

    if ($verify) {
        try { $handshake = Test-AdbEndpoint $targetHost ([int]$targetPort) }
        catch { Stop-WithError "${targetHost}:$targetPort did not answer an ADB handshake ($($_.Exception.GetBaseException().Message))" }
        if ($handshake -eq 'auth') { Write-Note "${targetHost}:$targetPort requires adb authorisation; approve the prompt on the device" }
    }
    $localLine = "${targetHost}:$targetPort$(if ($verify) { ' (verified)' })"
} else {
    $localLine = 'USB; TCP mode is enabled when you publish it'
}

# --- status -----------------------------------------------------------------

if ($action -eq 'status') {
    "Device:      $deviceLine"
    "Local adbd:  $localLine"
    ''
    if ($mode -eq 'tunnel') {
        $process = Get-Tunnel
        if ($process) { "Tunnel:      up (pid $($process.ProcessId)) $TunnelTarget -> 127.0.0.1:$Port" }
        else { "Tunnel:      down ($TunnelTarget port $Port)" }
    } else {
        (Invoke-Native (Resolve-Tailscale) @('serve', 'status')).Text
    }
    exit 0
}

# --- publish: reverse SSH tunnel --------------------------------------------

if ($mode -eq 'tunnel') {
    if (-not (Test-Path -LiteralPath $TunnelKey -PathType Leaf)) { Stop-WithError "ssh key not found: $TunnelKey" }
    [void](New-Item -ItemType Directory -Force -Path $StateDir)

    $forward = "${Port}:${targetHost}:$targetPort"
    $process = Get-Tunnel
    if ($process -and $process.CommandLine -notlike "*-R $forward *") {
        Write-Note 'the running tunnel points at a different device; restarting it'
        [void](Stop-Tunnel)
        Start-Sleep -Seconds 1
        $process = $null
    }

    $started = $null
    if ($process) {
        Write-Note "tunnel already running (pid $($process.ProcessId))"
    } else {
        if (Test-Path -LiteralPath $logFile) { Clear-Content -LiteralPath $logFile }
        # A hidden window of its own keeps ssh alive after this terminal closes.
        # Logging goes through -E because redirection would tie it to our handles.
        $sshArgs = "-n -i `"$TunnelKey`" -E `"$logFile`" -o BatchMode=yes -o ConnectTimeout=10 " +
            '-o ExitOnForwardFailure=yes -o StrictHostKeyChecking=accept-new ' +
            "-o ServerAliveInterval=30 -o ServerAliveCountMax=3 -N -R $forward $TunnelTarget"
        $started = Start-Process -FilePath $SshBin -ArgumentList $sshArgs -WindowStyle Hidden -PassThru
        Set-Content -LiteralPath $pidFile -Value $started.Id -Encoding ASCII
        if ($started.WaitForExit(3000)) {
            Remove-Item -LiteralPath $pidFile -Force
            Stop-WithError "tunnel failed to start: $(Get-TunnelLog)"
        }
    }

    $remoteNote = ''
    if ($verify) {
        # A slow link may still be connecting after three seconds.
        foreach ($attempt in 1..3) {
            $remote = Test-RemoteEndpoint
            if ($remote.Code -eq 0 -or ($started -and $started.HasExited)) { break }
            Start-Sleep -Seconds 2
        }
        if ($started -and $started.HasExited) {
            Remove-Item -LiteralPath $pidFile -Force
            Stop-WithError "tunnel failed: $(Get-TunnelLog)"
        }
        if ($remote.Code -ne 0) {
            if ($started) { [void](Stop-Tunnel) }
            Stop-WithError "127.0.0.1:$Port on $TunnelTarget did not answer ADB ($($remote.Text))"
        }
        $remoteNote = " (verified: $($remote.Text))"
    }

    "Device:      $deviceLine"
    "Local adbd:  $localLine"
    "Tunnel:      $TunnelTarget -> 127.0.0.1:$Port$remoteNote"
    ''
    "On $($TunnelTarget -replace '^.*@', ''):"
    "  adb connect 127.0.0.1:$Port"
    "Tear down with: emu-adb-tailscale --tunnel --off --port $Port"
    exit 0
}

# --- publish: Tailscale Serve -----------------------------------------------

$tailscale = Resolve-Tailscale
$result = Invoke-Native $tailscale @('serve', '--bg', '--yes', "--tcp=$Port", "tcp://${targetHost}:$targetPort")
if ($result.Code -ne 0) { Stop-WithError "tailscale serve failed: $($result.Text)" }
if ((Invoke-Native $tailscale @('serve', 'status', '--json')).Text -notmatch "`"$Port`"") {
    Stop-WithError "tailscale accepted the command but no serve config is registered for port $Port"
}
$ip = (Invoke-Native $tailscale @('ip', '-4')).Lines | Select-Object -First 1
if (-not $ip) { Stop-WithError 'could not determine the Tailscale IPv4 address' }

"Device:      $deviceLine"
"Local adbd:  $localLine"
"Tailnet:     ${ip}:$Port"
''
'From another tailnet machine:'
"  adb connect ${ip}:$Port"
"Tear down with: emu-adb-tailscale --off --port $Port"
