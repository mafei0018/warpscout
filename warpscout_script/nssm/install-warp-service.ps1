#requires -RunAsAdministrator
# ============================================================
# Install Cloudflare WARP Auto Failover as an NSSM service
# Safe for a shared nssm.exe installation:
# - Uses only the service name "WarpAuto"
# - Never stops, removes, or modifies any other NSSM service
# - If WarpAuto already exists, exits without changing it
# ============================================================

$ErrorActionPreference = "Stop"

$BaseDir =  $PSScriptRoot
$Nssm = Join-Path $BaseDir "nssm.exe"
$Script = Join-Path $BaseDir "warp-auto-service.ps1"
$WarpScout = Join-Path $BaseDir "warpscout.exe"
$PowerShell = Join-Path $env:SystemRoot "System32\WindowsPowerShell\v1.0\powershell.exe"
$ServiceName = "WarpAuto"
$LogDir = Join-Path $BaseDir "warp-logs"

Write-Host ""
Write-Host "========================================"
Write-Host "   WARP AUTO FAILOVER SERVICE INSTALL"
Write-Host "========================================"

# Validate files before making any service changes.
foreach ($File in @($Nssm, $Script, $WarpScout, $PowerShell)) {
    if (!(Test-Path -LiteralPath $File -PathType Leaf)) {
        throw "Required file not found: $File"
    }
}

New-Item -ItemType Directory -Force -Path $LogDir | Out-Null

# IMPORTANT: Do not touch an existing service. This NSSM executable may
# also be used by unrelated services on this computer.
$Existing = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
if ($Existing) {
    Write-Host ""
    Write-Host "Service '$ServiceName' already exists." -ForegroundColor Yellow
    Write-Host "No service was stopped, removed, or modified."
    Write-Host "Other NSSM-managed services are untouched."
    Write-Host ""
    Write-Host "To inspect it:"
    Write-Host "  `"$Nssm`" status $ServiceName"
    Write-Host ""
    Write-Host "To update only its script, stop WarpAuto, replace"
    Write-Host "warp-auto-service.ps1, then start WarpAuto again."
    exit 1
}

# Install a new, uniquely named service.
& $Nssm install $ServiceName $PowerShell
if ($LASTEXITCODE -ne 0) {
    throw "NSSM install failed with exit code $LASTEXITCODE"
}

try {
    $Settings = @(
        @("AppDirectory", $BaseDir),
        @("AppParameters", "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$Script`""),
        @("DisplayName", "Cloudflare WARP Auto Failover"),
        @("Description", "WARP MASQUE/MASQUE-H2 SOCKS5 proxy with periodic health checks and endpoint re-scan."),
        @("Start", "SERVICE_AUTO_START"),
        @("AppStdout", (Join-Path $LogDir "nssm-stdout.log")),
        @("AppStderr", (Join-Path $LogDir "nssm-stderr.log")),
        @("AppRotateFiles", "1"),
        @("AppRotateOnline", "1"),
        @("AppRotateBytes", "10485760"),
        @("AppRestartDelay", "5000"),
        @("ObjectName", "LocalSystem")
    )

    foreach ($Setting in $Settings) {
        & $Nssm set $ServiceName $Setting[0] $Setting[1]
        if ($LASTEXITCODE -ne 0) {
            throw "Failed to set NSSM option '$($Setting[0])' (exit code $LASTEXITCODE)"
        }
    }

# 启动服务
& $Nssm start $ServiceName

# 等待 Windows 服务完成启动，最多等待 60 秒
$Timeout = 60
$Elapsed = 0
$ServiceStatus = ""

while ($Elapsed -lt $Timeout) {

    Start-Sleep -Seconds 2
    $Elapsed += 2

    $Service = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue

    if ($Service) {
        $ServiceStatus = $Service.Status.ToString()

        if ($ServiceStatus -eq "Running") {
            Write-Host "WarpAuto started successfully!" -ForegroundColor Green
            break
        }

        if ($ServiceStatus -eq "Stopped") {
            throw "WarpAuto stopped unexpectedly. Check logs in $LogDir"
        }
    }
}

if ($ServiceStatus -ne "Running") {
    throw "WarpAuto did not reach Running state within $Timeout seconds. Current status: $ServiceStatus"
}
}
catch {
    Write-Host ""
    Write-Host "Installation/configuration error: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host "The newly created '$ServiceName' service may be partially configured."
    Write-Host "No other service was changed."
    throw
}

Write-Host ""
Write-Host "Service installed and start requested." -ForegroundColor Green
Write-Host "Service name : $ServiceName"
Write-Host "SOCKS5       : 0.0.0.0:1080"
Write-Host "Status       : `"$Nssm`" status $ServiceName"
Write-Host "Logs         : $LogDir"
