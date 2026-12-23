# Installs or removes emu-adb-tailscale for the current Windows user. No admin needed.
# The installed command runs the script in this folder, so `git pull` updates it.
param([string]$Target, [switch]$Uninstall)
$ErrorActionPreference = 'Stop'

$source = Join-Path $PSScriptRoot 'emu-adb-tailscale.cmd'
$binDir = Join-Path $HOME '.local\bin'
$shim = Join-Path $binDir 'emu-adb-tailscale.cmd'
$configDir = Join-Path $HOME '.config\emu-adb-tailscale'
$config = Join-Path $configDir 'config'

# Read and write PATH unexpanded, so entries such as %USERPROFILE%\bin survive.
function Get-UserPath {
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment')
    try { [string]$key.GetValue('Path', '', 'DoNotExpandEnvironmentNames') } finally { $key.Close() }
}
function Set-UserPath([string]$Value) {
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $true)
    try {
        $kind = if ($key.GetValueNames() -contains 'Path') { $key.GetValueKind('Path') } else { 'ExpandString' }
        $key.SetValue('Path', $Value, $kind)
    } finally { $key.Close() }
    # Clearing an unused variable makes Windows tell running apps to reload PATH.
    [Environment]::SetEnvironmentVariable('EMU_ADB_INSTALL_REFRESH', $null, 'User')
}
function Test-IsBinDir([string]$Entry) {
    [Environment]::ExpandEnvironmentVariables($Entry).TrimEnd('\') -eq $binDir
}

if ((Test-Path -LiteralPath $shim) -and (Get-Content -LiteralPath $shim -Raw) -notmatch 'emu-adb-tailscale\.cmd') {
    throw "$shim belongs to something else; leaving it alone"
}

if ($Uninstall) {
    if (Test-Path -LiteralPath $shim) { Remove-Item -LiteralPath $shim; "Removed $shim" }
    else { 'emu-adb-tailscale was not installed' }
    # Other tools may share this folder, so only drop it from PATH once it is empty.
    if ((Test-Path -LiteralPath $binDir) -and -not (Get-ChildItem -LiteralPath $binDir -Force | Select-Object -First 1)) {
        $entries = (Get-UserPath) -split ';'
        $kept = @($entries | Where-Object { -not (Test-IsBinDir $_) })
        if ($kept.Count -ne $entries.Count) { Set-UserPath ($kept -join ';'); "Removed $binDir from your PATH" }
    }
    if (Test-Path -LiteralPath $config) { "Kept your settings in $config" }
    exit 0
}

[void](New-Item -ItemType Directory -Force -Path $binDir, $configDir)
Set-Content -LiteralPath $shim -Encoding OEM -Value '@echo off', "call `"$($source -replace '%', '%%')`" %*", 'exit /b %ERRORLEVEL%'
"Installed $shim"

$path = Get-UserPath
if (-not ($path -split ';' | Where-Object { Test-IsBinDir $_ })) {
    Set-UserPath ((@($path.TrimEnd(';'), $binDir) | Where-Object { $_ }) -join ';')
    "Added $binDir to your PATH; open a new terminal to use it"
}

if ($Target) {
    $lines = @(if (Test-Path -LiteralPath $config) { Get-Content -LiteralPath $config -Encoding UTF8 | Where-Object { $_ -notmatch '^EMU_ADB_TUNNEL_TARGET=' } })
    [IO.File]::WriteAllLines($config, [string[]]($lines + "EMU_ADB_TUNNEL_TARGET=$Target"))
    "Tunnel target set to $Target in $config"
} elseif (-not (Test-Path -LiteralPath $config)) {
    'No tunnel target yet; run: .\install.cmd -Target user@host'
}
