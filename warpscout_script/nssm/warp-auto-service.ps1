# ============================================================
# WARP AUTO FAILOVER SOCKS5
# Priority: MASQUE -> MASQUE-H2
# Multiple endpoint failover
# Global SOCKS5: 0.0.0.0:1080
# Local internet gate: ping 1.1.1.1 before scan/connect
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

# Prefer TLS 1.2 for Windows PowerShell/.NET Framework HTTPS probes.
# This avoids relying on legacy .NET default protocol negotiation.
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
} catch {}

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
$HttpProbeTimeout = 6000
$TestRetryInterval = 2

# Runtime health monitoring
$HealthCheckInterval = 60       # Check every 60 seconds
$HealthFailureThreshold = 2     # Re-scan after 2 consecutive failures
$RescanDelay = 15                # Wait before a full re-scan

$TestURL = "https://www.cloudflare.com/cdn-cgi/trace"

# Local internet gate: ping 1.1.1.1 before any scan/connect.
$LocalPingTarget       = "1.1.1.1"
$LocalPingTimeoutMs    = 2000
$LocalPingRetrySeconds = 10

$LogDir = Join-Path $PSScriptRoot "warp-logs"
New-Item -ItemType Directory -Force -Path $LogDir | Out-Null

# Log/report retention. Files older than this are removed periodically.
$LogRetentionDays = 3
$CleanupIntervalHours = 3
$script:LastCleanup = [datetime]::MinValue

$script:CurrentProcess = $null
$script:Stopping = $false

# ------------------------------------------------------------
# PERIODIC LOG / REPORT CLEANUP
# ------------------------------------------------------------

function Invoke-LogCleanup {
    $Now = Get-Date

    if ($script:LastCleanup -ne [datetime]::MinValue) {
        if (($Now - $script:LastCleanup).TotalHours -lt $CleanupIntervalHours) {
            return
        }
    }

    $Cutoff = $Now.AddDays(-$LogRetentionDays)
    $Deleted = 0
    $Failed = 0

    # Script logs, scan stdout/stderr, and endpoint stdout/stderr.
    if (Test-Path -LiteralPath $LogDir) {
        Get-ChildItem -LiteralPath $LogDir -File -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTime -lt $Cutoff } |
            ForEach-Object {
                try {
                    Remove-Item -LiteralPath $_.FullName -Force -ErrorAction Stop
                    $Deleted++
                } catch {
                    $Failed++
                }
            }
    }

    # warpscout writes timestamped reports beside warpscout.exe.
    # Use the executable's directory, not the PowerShell script directory.
    $WarpscoutDir = Split-Path -Parent $Exe

    if (![string]::IsNullOrWhiteSpace($WarpscoutDir) -and
        (Test-Path -LiteralPath $WarpscoutDir -PathType Container)) {

        Get-ChildItem -LiteralPath $WarpscoutDir `
            -File `
            -Filter "warpscout-report-*.txt" `
            -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTime -lt $Cutoff } |
            ForEach-Object {
                try {
                    Remove-Item -LiteralPath $_.FullName -Force -ErrorAction Stop
                    $Deleted++
                } catch {
                    $Failed++
                }
            }
    }

    $script:LastCleanup = $Now
    if ($Deleted -gt 0 -or $Failed -gt 0) {
        Write-Log "Log cleanup: deleted=$Deleted failed=$Failed retention=${LogRetentionDays}d" "DarkGray"
        Write-FileLog "Log cleanup: deleted=$Deleted failed=$Failed retention_days=$LogRetentionDays"
    }
}

# ------------------------------------------------------------
# DEPENDENCY CHECK
# ------------------------------------------------------------

if (!(Test-Path -LiteralPath $Exe)) {
    Write-Host "[ERROR] warpscout.exe not found: $Exe" -ForegroundColor Red
    exit 1
}

Write-Host "[INFO] Native .NET HTTP probe enabled (no curl.exe required)." -ForegroundColor Green
Write-Host "[INFO] warpscout: $Exe"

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
    $LogFile = Join-Path $LogDir "warp-auto.log"

    # Rotate the script log at 5 MB to prevent unbounded growth.
    if ((Test-Path -LiteralPath $LogFile) -and
        ( (Get-Item -LiteralPath $LogFile).Length -ge 5MB )) {
        $Archive = Join-Path $LogDir ("warp-auto-" + (Get-Date -Format "yyyyMMdd-HHmmss") + ".log")
        Move-Item -LiteralPath $LogFile -Destination $Archive -Force
    }

    Add-Content -LiteralPath $LogFile -Value "[$Time] $Message" -Encoding UTF8
}

# ------------------------------------------------------------
# LOCAL INTERNET CHECK (ping 1.1.1.1)
# Returns $true if the host itself has outbound connectivity.
# ------------------------------------------------------------

function Test-LocalInternet {
    param(
        [string]$Target = $LocalPingTarget,
        [int]$TimeoutMs = $LocalPingTimeoutMs
    )

    $Ping = $null
    try {
        $Ping = New-Object System.Net.NetworkInformation.Ping
        $Reply = $Ping.Send($Target, $TimeoutMs)

        if ($null -ne $Reply -and $Reply.Status -eq [System.Net.NetworkInformation.IPStatus]::Success) {
            Write-Log "Local internet OK (ping $Target $($Reply.RoundtripTime)ms)" "Green"
            return $true
        }

        $Status = if ($null -ne $Reply) { $Reply.Status } else { "NoReply" }
        Write-Log "Local internet check failed (ping $Target -> $Status)" "Yellow"
        return $false
    }
    catch {
        Write-Log "Local internet check error: $($_.Exception.Message)" "Yellow"
        return $false
    }
    finally {
        if ($Ping) { $Ping.Dispose() }
    }
}

# Block until local internet is available; retry every N seconds.
function Wait-LocalInternet {
    while ($true) {
        if (Test-LocalInternet) {
            return $true
        }

        Write-Log "No local internet. Retrying in $LocalPingRetrySeconds seconds..." "Yellow"
        Write-FileLog "Local internet unavailable; retry in $LocalPingRetrySeconds seconds"
        Start-Sleep -Seconds $LocalPingRetrySeconds

        if ($script:Stopping) {
            return $false
        }
    }
}

# ------------------------------------------------------------
# CHECK PORT
# ------------------------------------------------------------

function Test-PortAvailable {
    # Preferred path: NetTCPIP cmdlet (Windows 10 / Server 2016+).
    # Fallback: try binding the port directly, so the check still
    # works on older Windows where Get-NetTCPConnection is absent.
    if (Get-Command Get-NetTCPConnection -ErrorAction SilentlyContinue) {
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

    # Fallback for systems without Get-NetTCPConnection.
    $Listener = $null
    try {
        $Listener = New-Object System.Net.Sockets.TcpListener(
            [System.Net.IPAddress]::Any, $ListenPort
        )
        $Listener.Start()
        return $true
    }
    catch {
        Write-Log "Port $ListenPort appears occupied (bind failed: $($_.Exception.Message))" "Red"
        return $false
    }
    finally {
        if ($Listener) {
            try { $Listener.Stop() } catch {}
        }
    }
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

        [void](Wait-AsyncTask -Task $Task -TimeoutMs 1000 -Operation "SOCKS5 listener connect")
        return $Client.Connected
    } catch {
        return $false
    } finally {
        if ($Client) {
            $Client.Dispose()
        }
    }
}


function Wait-AsyncTask {
    param(
        [Parameter(Mandatory=$true)]$Task,
        [int]$TimeoutMs = 6000,
        [string]$Operation = "Async operation"
    )

    try {
        $Completed = $Task.Wait([int]$TimeoutMs)
    }
    catch {
        # Task.Wait wraps the real network exception in AggregateException.
        # GetAwaiter().GetResult() rethrows the underlying exception.
        try {
            $Task.GetAwaiter().GetResult()
        }
        catch {
            throw ("{0} failed: {1}" -f $Operation, $_.Exception.Message)
        }
        return $true
    }

    if (!$Completed) {
        throw ("{0} timed out after {1} ms" -f $Operation, $TimeoutMs)
    }

    # Observe any fault/cancellation and surface its actual exception.
    try {
        $Task.GetAwaiter().GetResult()
    }
    catch {
        throw ("{0} failed: {1}" -f $Operation, $_.Exception.Message)
    }

    return $true
}

# ------------------------------------------------------------
# REAL WARP CONNECTIVITY TEST
# Native .NET SOCKS5 + TLS + HTTP. No curl/wget dependency.
# Uses SOCKS5 domain-name mode so DNS is resolved by the proxy.
# Compatible with Windows PowerShell 5.1 / .NET Framework.
# ------------------------------------------------------------

function Read-ExactBytes {
    param(
        [System.IO.Stream]$Stream,
        [int]$Count,
        [int]$TimeoutMs
    )

    $Buffer = New-Object byte[] $Count
    $Offset = 0
    while ($Offset -lt $Count) {
        $Task = $Stream.ReadAsync($Buffer, $Offset, ($Count - $Offset))
        [void](Wait-AsyncTask -Task $Task -TimeoutMs $TimeoutMs -Operation "SOCKS5 stream read")
        $Read = $Task.GetAwaiter().GetResult()
        if ($Read -le 0) {
            throw "Remote side closed the connection"
        }
        $Offset += $Read
    }
    return ,$Buffer
}

function Test-WarpConnectivity {
    param(
        [string]$ProxyAddress,
        [string]$URL
    )

    $Client = $null
    $NetworkStream = $null
    $TlsStream = $null
    $Stopwatch = [System.Diagnostics.Stopwatch]::StartNew()

    try {
        $Uri = [Uri]$URL
        if ($Uri.Scheme -ne "https") {
            throw "Only HTTPS probe URLs are supported: $URL"
        }

        # Parse 127.0.0.1:1080 from socks5h://127.0.0.1:1080
        $ProxyUri = [Uri]("http://" + ($ProxyAddress -replace '^socks5h?://', ''))
        $ProxyHost = $ProxyUri.Host
        $ProxyPort = $ProxyUri.Port

        $Client = New-Object System.Net.Sockets.TcpClient
        $ConnectTask = $Client.ConnectAsync($ProxyHost, $ProxyPort)
        [void](Wait-AsyncTask -Task $ConnectTask -TimeoutMs $HttpProbeTimeout -Operation "SOCKS5 proxy connect")

        $NetworkStream = $Client.GetStream()
        $NetworkStream.ReadTimeout = $HttpProbeTimeout
        $NetworkStream.WriteTimeout = $HttpProbeTimeout

        # SOCKS5 greeting: version 5, one method, no authentication.
        $Greeting = [byte[]](0x05, 0x01, 0x00)
        $NetworkStream.Write($Greeting, 0, $Greeting.Length)
        $GreetingReply = Read-ExactBytes -Stream $NetworkStream -Count 2 -TimeoutMs $HttpProbeTimeout

        if ($GreetingReply[0] -ne 0x05 -or $GreetingReply[1] -ne 0x00) {
            throw ("SOCKS5 no-auth negotiation rejected (reply {0}/{1})" -f $GreetingReply[0], $GreetingReply[1])
        }

        # SOCKS5 CONNECT request using a domain name (ATYP=3).
        $HostBytes = [System.Text.Encoding]::ASCII.GetBytes($Uri.DnsSafeHost)
        if ($HostBytes.Length -lt 1 -or $HostBytes.Length -gt 255) {
            throw "Target hostname length is invalid"
        }

        $PortBytes = [System.BitConverter]::GetBytes([uint16]$Uri.Port)
        [Array]::Reverse($PortBytes)
        $Request = New-Object byte[] (7 + $HostBytes.Length)
        $Request[0] = 0x05
        $Request[1] = 0x01
        $Request[2] = 0x00
        $Request[3] = 0x03
        $Request[4] = [byte]$HostBytes.Length
        [Array]::Copy($HostBytes, 0, $Request, 5, $HostBytes.Length)
        [Array]::Copy($PortBytes, 0, $Request, 5 + $HostBytes.Length, 2)
        $NetworkStream.Write($Request, 0, $Request.Length)

        $ReplyHead = Read-ExactBytes -Stream $NetworkStream -Count 4 -TimeoutMs $HttpProbeTimeout
        if ($ReplyHead[0] -ne 0x05 -or $ReplyHead[1] -ne 0x00) {
            throw ("SOCKS5 CONNECT failed, reply code 0x{0:X2}" -f $ReplyHead[1])
        }

        # Consume the variable-length bound address and port.
        switch ($ReplyHead[3]) {
            0x01 { $TailCount = 6 } # IPv4 + port
            0x04 { $TailCount = 18 } # IPv6 + port
            0x03 {
                $LenByte = Read-ExactBytes -Stream $NetworkStream -Count 1 -TimeoutMs $HttpProbeTimeout
                $TailCount = [int]$LenByte[0] + 2
            }
            default { throw "Invalid SOCKS5 address type in reply" }
        }
        [void](Read-ExactBytes -Stream $NetworkStream -Count $TailCount -TimeoutMs $HttpProbeTimeout)

        # TLS over the established SOCKS5 tunnel; validate the certificate.
        $TlsStream = New-Object System.Net.Security.SslStream($NetworkStream, $false)
        $TlsStream.ReadTimeout = $HttpProbeTimeout
        $TlsStream.WriteTimeout = $HttpProbeTimeout
        # Explicit TLS 1.2 is broadly supported by Cloudflare and avoids
        # legacy .NET Framework default-protocol negotiation failures.
        $AuthTask = $TlsStream.AuthenticateAsClientAsync(
            $Uri.DnsSafeHost,
            $null,
            [System.Security.Authentication.SslProtocols]::Tls12,
            $false
        )
        [void](Wait-AsyncTask -Task $AuthTask -TimeoutMs $HttpProbeTimeout -Operation "TLS handshake")

        $PathAndQuery = $Uri.PathAndQuery
        if ([string]::IsNullOrEmpty($PathAndQuery)) { $PathAndQuery = "/" }
        $HttpRequest = "GET $PathAndQuery HTTP/1.1`r`nHost: $($Uri.DnsSafeHost)`r`nUser-Agent: WarpAuto-PowerShell/1.0`r`nConnection: close`r`nAccept: */*`r`n`r`n"
        $RequestBytes = [System.Text.Encoding]::ASCII.GetBytes($HttpRequest)
        $TlsStream.Write($RequestBytes, 0, $RequestBytes.Length)
        $TlsStream.Flush()

        # Read the status line (bounded read, no full response download).
        $Reader = New-Object System.IO.StreamReader($TlsStream, [System.Text.Encoding]::ASCII, $false, 1024, $true)
        $StatusLine = $Reader.ReadLine()
        if ([string]::IsNullOrWhiteSpace($StatusLine)) {
            throw "Empty HTTP response"
        }
        if ($StatusLine -notmatch '^HTTP/\d(?:\.\d)?\s+(\d{3})') {
            throw "Invalid HTTP status line: $StatusLine"
        }

        $StatusCode = [int]$Matches[1]
        if ($StatusCode -lt 200 -or $StatusCode -ge 500) {
            throw "HTTP probe returned status $StatusCode"
        }

        $Stopwatch.Stop()
        Write-FileLog "Connectivity test passed: $ProxyAddress status=$StatusCode elapsed_ms=$($Stopwatch.ElapsedMilliseconds)"
        return $true
    }
    catch {
        $Stopwatch.Stop()
        $ErrorText = $_.Exception.Message
        if ($_.Exception.InnerException) {
            $ErrorText = $_.Exception.InnerException.Message
        }
        Write-Log "Connectivity test failed: $ErrorText" "Yellow"
        Write-FileLog "Connectivity test failed: $ErrorText"

        # Extra diagnostic: is the host itself offline?
        if (!(Test-LocalInternet)) {
            Write-Log "Diagnosis: local internet is DOWN (ping $LocalPingTarget failed)." "Red"
            Write-FileLog "Diagnosis: local internet down during connectivity test"
        }
        return $false
    }
    finally {
        if ($TlsStream) { $TlsStream.Dispose() }
        if ($NetworkStream) { $NetworkStream.Dispose() }
        if ($Client) { $Client.Close() }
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

    Write-Log "Proxy is active; health checks every $HealthCheckInterval seconds." "Green"
    Write-FileLog "ACTIVE protocol=$Protocol endpoint=$Endpoint listen=${ListenIP}:${ListenPort}"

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
# MAIN SUPERVISOR
# NSSM runs this script continuously as a Windows service.
# On health failure: stop current tunnel -> rescan all endpoints.
# ------------------------------------------------------------

Write-Host ""
Write-Host "========================================"
Write-Host "       WARP AUTO FAILOVER SERVICE"
Write-Host "========================================"

Write-Host "Listen       : ${ListenIP}:${ListenPort}"
Write-Host "Priority     : MASQUE -> MASQUE-H2"
Write-Host "Test URL     : $TestURL"
Write-Host "Local gate   : ping $LocalPingTarget every $LocalPingRetrySeconds s"
Write-Host "Health check : every $HealthCheckInterval seconds"
Write-Host "Fail count   : $HealthFailureThreshold consecutive failures"
Write-Host "Log dir      : $LogDir"

Write-FileLog "========== WARP AUTO FAILOVER SERVICE STARTED =========="
Write-Log "Log retention: $LogRetentionDays days; cleanup interval: $CleanupIntervalHours hours." "DarkGray"
Invoke-LogCleanup

# Startup local internet gate (does not exit; main loop will wait).
Write-Log "Checking local internet (ping $LocalPingTarget)..." "Cyan"
if (!(Test-LocalInternet)) {
    Write-Log "Local internet unavailable at startup. Will retry every $LocalPingRetrySeconds seconds." "Yellow"
    Write-FileLog "Startup: local internet unavailable"
}

try {
    while ($true) {
        try {
            Invoke-LogCleanup

            # Gate: require local internet before scanning/connecting.
            if (!(Test-LocalInternet)) {
                Write-Log "Local internet unavailable. Skipping scan. Retry every $LocalPingRetrySeconds seconds." "Yellow"
                Write-FileLog "Local internet unavailable; skip scan/connect"
                Stop-CurrentWarp
                [void](Wait-LocalInternet)
                continue
            }

            if (!(Test-PortAvailable)) {
                Write-Log "Port busy. Waiting $RescanDelay seconds before retry." "Red"
                Start-Sleep -Seconds $RescanDelay
                continue
            }

            $FoundWorkingEndpoint = $false

            foreach ($Protocol in @("masque", "masque-h2")) {
                $Endpoints = @(Get-WarpEndpoints -Protocol $Protocol)

                if ($Endpoints.Count -eq 0) {
                    Write-Log "No endpoints found for $Protocol" "Yellow"
                    continue
                }

                Write-Log "Found $($Endpoints.Count) endpoints for $Protocol" "Cyan"
                $Index = 0

                foreach ($Endpoint in $Endpoints) {
                    $Index++
                    Write-Host ""
                    Write-Host "========================================"
                    Write-Log "Trying $Protocol node $Index / $($Endpoints.Count): $Endpoint" "Cyan"

                    if (!(Test-WarpEndpoint -Protocol $Protocol -Endpoint $Endpoint)) {
                        continue
                    }

                    $FoundWorkingEndpoint = $true
                    $ConsecutiveFailures = 0

                    # Keep the working tunnel alive and periodically verify
                    # real internet connectivity through the SOCKS5 proxy.
while ($true) {
    Start-Sleep -Seconds $HealthCheckInterval

    # Gate: if the host itself is offline, do NOT count this as a
    # tunnel failure. Wait for local internet to come back instead
    # of kicking a healthy endpoint out of the pool.
    if (!(Test-LocalInternet)) {
        Write-Log "Local internet down during health check; skipping failure count." "Yellow"
        Write-FileLog "Health check skipped: local internet down"
        $ConsecutiveFailures = 0
        continue
    }

    if (!$script:CurrentProcess) {
        Write-Log "Active process reference lost; full re-scan required." "Red"
        break
    }

    $script:CurrentProcess.Refresh()

    if ($script:CurrentProcess.HasExited) {
        Write-Log "WARP process exited unexpectedly; full re-scan required." "Red"
        Write-FileLog "FAIL process exited endpoint=$Endpoint"
        $script:CurrentProcess = $null
        break
    }

    if (!(Test-SocksListening -IP "127.0.0.1" -Port $ListenPort)) {
        Write-Log "SOCKS5 listener disappeared; full re-scan required." "Red"
        Write-FileLog "FAIL SOCKS listener disappeared endpoint=$Endpoint"
        break
    }

    Write-Log "Health check: testing $Endpoint" "Cyan"
    $ProxyAddress = "socks5h://127.0.0.1:$ListenPort"

    if (Test-WarpConnectivity -ProxyAddress $ProxyAddress -URL $TestURL) {
        $ConsecutiveFailures = 0
        Write-Log "Health check OK. Endpoint remains active." "Green"
        continue
    }

    $ConsecutiveFailures++
    Write-Log "Health failure $ConsecutiveFailures / $HealthFailureThreshold" "Yellow"

    if ($ConsecutiveFailures -ge $HealthFailureThreshold) {
        Write-Log "Health threshold reached. Stop tunnel and re-scan all endpoints." "Red"
        Write-FileLog "FAIL health threshold reached endpoint=$Endpoint"
        break
    }
}
                    # Stop the old endpoint before the next scan/start.
                    Stop-CurrentWarp
                    break
                }

                if ($FoundWorkingEndpoint) {
                    # The endpoint either failed its health check or exited.
                    # Always restart the scan from MASQUE priority.
                    break
                }
            }

            if (!$FoundWorkingEndpoint) {
                Write-Log "No working endpoint found. Retry full scan in $RescanDelay seconds." "Yellow"
                Write-FileLog "No working endpoint; next scan in $RescanDelay seconds"
                Stop-CurrentWarp
                Start-Sleep -Seconds $RescanDelay
            } else {
                Write-Log "Active endpoint stopped. Re-scanning from MASQUE priority..." "Yellow"
                Start-Sleep -Seconds 3
            }
        }
        catch {
            Write-Log "Supervisor cycle error: $($_.Exception.Message)" "Red"
            Write-FileLog "Supervisor cycle error: $($_.Exception.ToString())"
            Stop-CurrentWarp
            Start-Sleep -Seconds $RescanDelay
        }
    }
}
finally {
    Write-Log "Stopping WARP service and cleaning up..." "Yellow"
    Stop-CurrentWarp
    Write-FileLog "========== WARP AUTO FAILOVER SERVICE STOPPED =========="
}