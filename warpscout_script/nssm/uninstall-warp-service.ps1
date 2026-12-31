#requires -RunAsAdministrator
# ============================================================
# Uninstall Cloudflare WARP Auto Failover NSSM service
# Safe for a shared nssm.exe installation:
# - Uses only the service name "WarpAuto"
# - Never stops, removes, or modifies any other NSSM service
# - If WarpAuto does not exist, exits without changing anything
# ============================================================

$ErrorActionPreference = "Stop"

$BaseDir     = $PSScriptRoot
$Nssm        = Join-Path $BaseDir "nssm.exe"
$ServiceName = "WarpAuto"
$LogDir      = Join-Path $BaseDir "warp-logs"

Write-Host ""
Write-Host "========================================"
Write-Host "   WARP AUTO FAILOVER SERVICE UNINSTALL"
Write-Host "========================================"

# Validate nssm.exe before making any service changes.
if (!(Test-Path -LiteralPath $Nssm -PathType Leaf)) {
    throw "Required file not found: $Nssm"
}

# IMPORTANT: Do not touch any service other than WarpAuto. This NSSM
# executable may also be used by unrelated services on this computer.
$Existing = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
if (!$Existing) {
    Write-Host ""
    Write-Host "Service '$ServiceName' does not exist." -ForegroundColor Yellow
    Write-Host "Nothing to uninstall. No other service was changed."
    exit 0
}

Write-Host ""
Write-Host "Found service '$ServiceName' (Status: $($Existing.Status))."
Write-Host "Stopping and removing only this service..."

try {
    # Stop the service if it is running (or pending).
    if ($Existing.Status -ne "Stopped") {
        & $Nssm stop $ServiceName
        if ($LASTEXITCODE -ne 0) {
            throw "NSSM stop failed with exit code $LASTEXITCODE"
        }

        # Wait for the service to reach Stopped state, up to 60 seconds.
        $Timeout = 60
        $Elapsed = 0
        $ServiceStatus = $Existing.Status.ToString()

        while ($Elapsed -lt $Timeout) {
            Start-Sleep -Seconds 2
            $Elapsed += 2

            $Service = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
            if (!$Service) { break }

            $ServiceStatus = $Service.Status.ToString()
            if ($ServiceStatus -eq "Stopped") { break }
        }

        if ($ServiceStatus -ne "Stopped") {
            throw "WarpAuto did not reach Stopped state within $Timeout seconds. Current status: $ServiceStatus"
        }
    }

    # Remove the service definition (does not touch other NSSM services).
    & $Nssm remove $ServiceName confirm
    if ($LASTEXITCODE -ne 0) {
        throw "NSSM remove failed with exit code $LASTEXITCODE"
    }

    # Verify removal.
    $StillThere = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
    if ($StillThere) {
        throw "Service '$ServiceName' still exists after removal."
    }
}
catch {
    Write-Host ""
    Write-Host "Uninstall error: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host "No other service was changed."
    throw
}

Write-Host ""
Write-Host "Service '$ServiceName' removed successfully." -ForegroundColor Green
Write-Host "Other NSSM-managed services are untouched."
Write-Host ""
Write-Host "Note: Log files in '$LogDir' were NOT deleted."
Write-Host "      Remove them manually if no longer needed."