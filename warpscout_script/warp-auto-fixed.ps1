# ============================================================
# WARP AUTO FAILOVER SOCKS5
# Priority: MASQUE -> MASQUE-H2
# Multiple endpoint failover
# Global SOCKS5: 0.0.0.0:1080
# Compatible: Windows PowerShell 5.1 / PowerShell 7
# ============================================================

# UTF-8 console
try {
    chcp 65001 | Out-Null
    [Console]::InputEncoding = [System.Text.UTF8Encoding]::new($false)
    [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
    $OutputEncoding = [System.Text.UTF8Encoding]::new($false)
} catch {}

$ErrorActionPreference = "Stop"

# ------------------------------------------------------------
# BASIC CONFIG
# ------------------------------------------------------------

$Exe = Join-Path $PSScriptRoot "warpscout.exe"

# Listen on all IPv4 interfaces
$ListenIP = "0.0.0.0"
$ListenPort = 1080

$MasqueSNI = "www.apple.com"

$StartupTimeout = 20
$ConnectTimeout = 3
$CurlMaxTime = 6
$TestRetryInterval = 2

$TestURL = "https://www.cloudflare.com/cdn-cgi/trace"

$LogDir = Join-Path $PSScriptRoot "warp-logs"
New-Item -ItemType Directory -Force -Path $LogDir | Out-Null

$script:CurrentProcess = $null
$script:Stopping = $false

# ------------------------------------------------------------
# DEPENDENCY CHECK
# ------------------------------------------------------------

if (!(Test-Path -LiteralPath $Exe)) {
    Write-Host "[ERROR] warpscout.exe not found: $Exe" -ForegroundColor Red
    exit 1
}

$CurlCommand = Get-Command curl.exe -ErrorAction SilentlyContinue
if (!$CurlCommand) {
    Write-Host "[ERROR] curl.exe not found" -ForegroundColor Red
    exit 1
}
$CurlExe = $CurlCommand.Source

# ------------------------------------------------------------
# LOG
# ------------------------------------------------------------

function Write-Log {
    param(
        [string]$Message,
        [string]$Color = "White"
    )

    $Time = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    Write-Host "[$Time] $Message" -ForegroundColor $Color
}

function Write-FileLog {
    param([string]$Message)

    $Time = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    Add-Content -LiteralPath (Join-Path $LogDir "warp-auto.log") `
        -Value "[$Time] $Message" -Encoding UTF8
}

# ------------------------------------------------------------
# CHECK PORT
# ------------------------------------------------------------

function Test-PortAvailable {
    $Connection = Get-NetTCPConnection `
        -LocalPort $ListenPort `
        -State Listen `
        -ErrorAction SilentlyContinue

    if ($Connection) {
        Write-Log "Port $ListenPort is already occupied" "Red"

        $Connection | ForEach-Object {
            Write-Host "PID: $($_.OwningProcess)"
        }

        return $false
    }

    return $true
}

# ------------------------------------------------------------
# STOP PROCESS
# ------------------------------------------------------------

function Stop-WarpProcess {
    param($Process)

    if ($null -eq $Process) {
        return
    }

    try {
        $Process.Refresh()

        if (!$Process.HasExited) {
            Write-Log "Stopping WARP process PID=$($Process.Id)" "Yellow"
            Stop-Process -Id $Process.Id -Force -ErrorAction SilentlyContinue
            [void]$Process.WaitForExit(3000)
        }
    } catch {
        Write-Log "Process cleanup warning: $($_.Exception.Message)" "Yellow"
    }
}

# ------------------------------------------------------------
# SCAN ENDPOINTS
# ------------------------------------------------------------

function Get-WarpEndpoints {
    param([string]$Protocol)

    Write-Host ""
    Write-Host "========================================"
    Write-Host " SCANNING: $Protocol"
    Write-Host "========================================"

    $TimeTag = Get-Date -Format "yyyyMMdd-HHmmss"
    $StdOut = Join-Path $LogDir "scan-$Protocol-$TimeTag.out.log"
    $StdErr = Join-Path $LogDir "scan-$Protocol-$TimeTag.err.log"

    if ($Protocol -eq "masque") {
        $Arguments = @("scan", "-p", "masque")
    } else {
        $Arguments = @(
            "scan",
            "-p", "masque-h2",
            "-masque-sni", $MasqueSNI
        )
    }

    try {
        $ScanProcess = Start-Process `
            -FilePath $Exe `
            -ArgumentList $Arguments `
            -WorkingDirectory $PSScriptRoot `
            -WindowStyle Hidden `
            -RedirectStandardOutput $StdOut `
            -RedirectStandardError $StdErr `
            -Wait `
            -PassThru

        $ScanExitCode = $ScanProcess.ExitCode
    } catch {
        Write-Log "Scan process failed: $($_.Exception.Message)" "Red"
        return @()
    }

    $Output = @()

    if (Test-Path -LiteralPath $StdOut) {
        $Output += Get-Content -LiteralPath $StdOut -Encoding UTF8
    }

    if (Test-Path -LiteralPath $StdErr) {
        $Output += Get-Content -LiteralPath $StdErr -Encoding UTF8
    }

    $Output | ForEach-Object { Write-Host $_ }

    if ($ScanExitCode -ne 0) {
        Write-Log "Scan failed: ExitCode=$ScanExitCode" "Yellow"
        return @()
    }

    $Text = $Output -join "`n"

    # Extract IPv4:port endpoints from warpscout scan output
    $Endpoints = @(
        [regex]::Matches(
            $Text,
            '(?m)^\s*((?:\d{1,3}\.){3}\d{1,3}:\d{1,5})\s+'
        ) | ForEach-Object {
            $_.Groups[1].Value
        } | Select-Object -Unique
    )

    Write-Log "Found $($Endpoints.Count) endpoints" "Cyan"
    return $Endpoints
}

# ------------------------------------------------------------
# CHECK SOCKS5 LISTENER
# ------------------------------------------------------------

function Test-SocksListening {
    param(
        [string]$IP = "127.0.0.1",
        [int]$Port = 1080
    )

    $Client = $null

    try {
        $Client = New-Object System.Net.Sockets.TcpClient
        $Task = $Client.ConnectAsync($IP, $Port)

        if (!$Task.Wait(1000)) {
            return $false
        }

        return $Client.Connected
    } catch {
        return $false
    } finally {
        if ($Client) {
            $Client.Dispose()
        }
    }
}

# ------------------------------------------------------------
# REAL WARP CONNECTIVITY TEST
# Run curl as a separate process.
# This prevents native stderr/exit errors from terminating
# the PowerShell script when ErrorActionPreference = Stop.
# ------------------------------------------------------------

function Test-WarpConnectivity {
    param(
        [string]$ProxyAddress,
        [string]$URL
    )

    $TimeTag = Get-Date -Format "yyyyMMdd-HHmmss-fff"
    $CurlOut = Join-Path $LogDir "curl-$TimeTag.out.log"
    $CurlErr = Join-Path $LogDir "curl-$TimeTag.err.log"

    $CurlArguments = @(
        "--silent",
        "--show-error",
        "--fail",
        "--proxy", $ProxyAddress,
        "--connect-timeout", "$ConnectTimeout",
        "--max-time", "$CurlMaxTime",
        $URL,
        "-o", "NUL"
    )

    try {
        $CurlProcess = Start-Process `
            -FilePath $CurlExe `
            -ArgumentList $CurlArguments `
            -WorkingDirectory $PSScriptRoot `
            -WindowStyle Hidden `
            -RedirectStandardOutput $CurlOut `
            -RedirectStandardError $CurlErr `
            -Wait `
            -PassThru

        $ExitCode = $CurlProcess.ExitCode

        if ($ExitCode -eq 0) {
            Write-FileLog "Connectivity test passed: $ProxyAddress"
            return $true
        }

        $ErrorText = ""
        if (Test-Path -LiteralPath $CurlErr) {
            $ErrorText = (Get-Content -LiteralPath $CurlErr -Raw -ErrorAction SilentlyContinue).Trim()
        }

        if ([string]::IsNullOrWhiteSpace($ErrorText)) {
            $ErrorText = "curl exit code $ExitCode"
        }

        Write-Log "Connectivity test failed: $ErrorText" "Yellow"
        Write-FileLog "Connectivity test failed: $ErrorText"
        return $false
    } catch {
        Write-Log "Unable to execute curl: $($_.Exception.Message)" "Yellow"
        Write-FileLog "curl execution error: $($_.Exception.Message)"
        return $false
    } finally {
        # Keep log files for diagnosis. They are small and contain no response body.
    }
}

# ------------------------------------------------------------
# TEST WARP ENDPOINT
# ------------------------------------------------------------

function Test-WarpEndpoint {
    param(
        [string]$Protocol,
        [string]$Endpoint
    )

    Write-Host ""
    Write-Host "----------------------------------------"
    Write-Host "Protocol : $Protocol"
    Write-Host "Endpoint : $Endpoint"
    Write-Host "----------------------------------------"

    $TimeTag = Get-Date -Format "yyyyMMdd-HHmmss"
    $StdOut = Join-Path $LogDir "warp-$Protocol-$TimeTag.out.log"
    $StdErr = Join-Path $LogDir "warp-$Protocol-$TimeTag.err.log"

    $Arguments = @(
        "socks",
        "-e", $Endpoint,
        "-P", "$ListenPort",
        "-l", $ListenIP,
        "-p", $Protocol
    )

    if ($Protocol -eq "masque-h2") {
        $Arguments += @("-masque-sni", $MasqueSNI)
    }

    try {
        $Process = Start-Process `
            -FilePath $Exe `
            -ArgumentList $Arguments `
            -WorkingDirectory $PSScriptRoot `
            -WindowStyle Hidden `
            -RedirectStandardOutput $StdOut `
            -RedirectStandardError $StdErr `
            -PassThru

        $script:CurrentProcess = $Process
    } catch {
        Write-Log "Cannot start node: $($_.Exception.Message)" "Red"
        return $false
    }

    # --------------------------------------------------------
    # WAIT FOR SOCKS5 PORT
    # --------------------------------------------------------

    Write-Log "Waiting for SOCKS5 listener..." "Cyan"

    $Deadline = (Get-Date).AddSeconds($StartupTimeout)
    $Listening = $false

    while ((Get-Date) -lt $Deadline) {
        $Process.Refresh()

        if ($Process.HasExited) {
            Write-Log "WARP process exited unexpectedly" "Red"
            Stop-WarpProcess $Process
            $script:CurrentProcess = $null
            return $false
        }

        if (Test-SocksListening -IP "127.0.0.1" -Port $ListenPort) {
            $Listening = $true
            break
        }

        Start-Sleep -Milliseconds 500
    }

    if (!$Listening) {
        Write-Log "SOCKS5 startup timeout" "Red"
        Stop-WarpProcess $Process
        $script:CurrentProcess = $null
        return $false
    }

    Write-Log "SOCKS5 listener started on ${ListenIP}:${ListenPort}" "Green"

    # --------------------------------------------------------
    # REAL NETWORK TEST
    # --------------------------------------------------------

    Write-Log "Testing real WARP connectivity..." "Cyan"

    $Connected = $false
    $TestDeadline = (Get-Date).AddSeconds($StartupTimeout)

    while ((Get-Date) -lt $TestDeadline) {
        $Process.Refresh()

        if ($Process.HasExited) {
            Write-Log "WARP process exited during test" "Red"
            break
        }

        $ProxyAddress = "socks5h://127.0.0.1:$ListenPort"

        if (Test-WarpConnectivity -ProxyAddress $ProxyAddress -URL $TestURL) {
            $Connected = $true
            break
        }

        Start-Sleep -Seconds $TestRetryInterval
    }

    if (!$Connected) {
        Write-Log "Connection test failed; moving to next endpoint" "Red"
        Stop-WarpProcess $Process
        $script:CurrentProcess = $null
        return $false
    }

    # --------------------------------------------------------
    # SUCCESS
    # --------------------------------------------------------

    Write-Host ""
    Write-Host "========================================"
    Write-Host "       WARP PROXY CONNECTED!"
    Write-Host "========================================"

    Write-Host "Protocol : $Protocol"
    Write-Host "Endpoint : $Endpoint"
    Write-Host "SOCKS5   : ${ListenIP}:${ListenPort}"

    Write-Host ""
    Write-Host "Proxy is running. Press Ctrl+C to stop."

    return $true
}

# ------------------------------------------------------------
# CLEANUP
# ------------------------------------------------------------

function Stop-CurrentWarp {
    if ($script:CurrentProcess) {
        Stop-WarpProcess $script:CurrentProcess
        $script:CurrentProcess = $null
    }
}

# ------------------------------------------------------------
# MAIN
# ------------------------------------------------------------

Write-Host ""
Write-Host "========================================"
Write-Host "       WARP AUTO FAILOVER"
Write-Host "========================================"

Write-Host "Listen   : ${ListenIP}:${ListenPort}"
Write-Host "Priority : MASQUE -> MASQUE-H2"
Write-Host "Test URL : $TestURL"
Write-Host "Log dir  : $LogDir"

if (!(Test-PortAvailable)) {
    Write-Log "Please stop the process using port $ListenPort first." "Red"
    exit 1
}

$Protocols = @(
    "masque",
    "masque-h2"
)

try {
    foreach ($Protocol in $Protocols) {
        if ($script:Stopping) {
            break
        }

        $Endpoints = @(Get-WarpEndpoints -Protocol $Protocol)

        if ($Endpoints.Count -eq 0) {
            Write-Log "No endpoints found: $Protocol" "Yellow"
            continue
        }

        Write-Host ""
        Write-Log "Found $($Endpoints.Count) endpoints for $Protocol" "Cyan"

        $Index = 0

        foreach ($Endpoint in $Endpoints) {
            if ($script:Stopping) {
                break
            }

            $Index++

            Write-Host ""
            Write-Host "========================================"
            Write-Log "Trying node $Index / $($Endpoints.Count): $Endpoint" "Cyan"

            $Success = Test-WarpEndpoint `
                -Protocol $Protocol `
                -Endpoint $Endpoint

            if ($Success) {
                # Keep the working proxy alive.
                # If the process exits, continue to the next endpoint.
                while ($true) {
                    Start-Sleep -Seconds 2

                    if ($script:Stopping) {
                        break
                    }

                    if (!$script:CurrentProcess) {
                        break
                    }

                    $script:CurrentProcess.Refresh()

                    if ($script:CurrentProcess.HasExited) {
                        Write-Log "Active WARP process exited!" "Red"
                        $script:CurrentProcess = $null
                        break
                    }
                }

                if ($script:Stopping) {
                    break
                }

                Write-Log "Trying next endpoint..." "Yellow"
                continue
            }
        }

        Write-Log "All $Protocol nodes failed" "Yellow"
    }
}
catch {
    Write-Log "Fatal script error: $($_.Exception.Message)" "Red"
    Write-FileLog "Fatal script error: $($_.Exception.ToString())"
}
finally {
    Stop-CurrentWarp
}

Write-Host ""
Write-Host "========================================"
Write-Host "       ALL WARP ENDPOINTS FAILED"
Write-Host "========================================"

exit 1
