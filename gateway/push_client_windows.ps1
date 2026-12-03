<#
.SYNOPSIS
    NeoServer Custom Metrics JSON v1 Collector & HTTP Push Client for Windows.
.DESCRIPTION
    Collects Windows CPU, Memory, Disks, and Network metrics via CIM/WMI and
    pushes a compliant JSON v1 sample to a NeoServer SSH Gateway running
    gateway_push_server.py. Run periodically via Windows Task Scheduler.
.EXAMPLE
    powershell.exe -ExecutionPolicy Bypass -File .\push_client_windows.ps1 `
        -GatewayUrl "https://gateway.example.com/api/v1/metrics/win-workstation" `
        -BearerToken "YOUR_SECRET_TOKEN"
#>
param(
    [Parameter(Mandatory = $true)]
    [string]$GatewayUrl,

    [Parameter(Mandatory = $true)]
    [string]$BearerToken,

    [string]$HostnameOverride = $env:COMPUTERNAME,
    [int]$TimeoutSeconds = 10
)

$ErrorActionPreference = "Stop"

# 1. OS & Uptime
$osInfo = Get-CimInstance -ClassName Win32_OperatingSystem
$uptimeSeconds = [int64][Math]::Max(0, ((Get-Date) - $osInfo.LastBootUpTime).TotalSeconds)
$osDisplay = "$($osInfo.Caption) ($($osInfo.Version))"

# 2. CPU (total + per-core via Win32_PerfFormattedData_PerfOS_Processor)
$cpuHardware = Get-CimInstance -ClassName Win32_Processor | Select-Object -First 1
$procSamples = Get-CimInstance -ClassName Win32_PerfFormattedData_PerfOS_Processor
$totalSample = $procSamples | Where-Object { $_.Name -eq "_Total" } | Select-Object -First 1
$coreSamples = $procSamples | Where-Object { $_.Name -match '^\d+$' } | Sort-Object { [int]$_.Name }

$coreCount = if ($coreSamples.Count -gt 0) { $coreSamples.Count } else { [Math]::Max(1, [int]$env:NUMBER_OF_PROCESSORS) }
$usagePct = if ($totalSample) { [Math]::Min(100, [Math]::Max(0, [double]$totalSample.PercentProcessorTime)) } else { 0.0 }

$coresArray = @()
foreach ($c in $coreSamples) {
    $cUsage = [Math]::Min(100, [Math]::Max(0, [double]$c.PercentProcessorTime))
    $coresArray += @{
        usagePercent  = [Math]::Round($cUsage, 2)
        userPercent   = [Math]::Min(100, [Math]::Max(0, [double]$c.PercentUserTime))
        systemPercent = [Math]::Min(100, [Math]::Max(0, [double]$c.PercentPrivilegedTime))
    }
}

$cpuObj = @{
    model        = $cpuHardware.Name.Trim()
    coreCount    = $coreCount
    usagePercent = [Math]::Round($usagePct, 2)
}
if ($coresArray.Count -eq $coreCount -and $coreCount -le 256) {
    $cpuObj.cores = $coresArray
}

# 3. Memory (KB -> Bytes, adhering to used + buffer + cache <= total)
$totalMemBytes = [int64]$osInfo.TotalVisibleMemorySize * 1024
$freeMemBytes  = [int64]$osInfo.FreePhysicalMemory * 1024
$usedMemBytes  = [Math]::Max(0, [Math]::Min($totalMemBytes, $totalMemBytes - $freeMemBytes))

$memObj = @{
    totalBytes     = $totalMemBytes
    usedBytes      = $usedMemBytes
    availableBytes = [Math]::Min($totalMemBytes, $freeMemBytes)
}

# 4. Fixed Disks (unique DeviceID, DriveType=3)
$disksArray = @()
$logicalDisks = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DriveType=3"
foreach ($d in $logicalDisks) {
    if ($null -eq $d.Size -or [int64]$d.Size -le 0) { continue }
    $totB  = [int64]$d.Size
    $freeB = [Math]::Min($totB, [int64]$d.FreeSpace)
    $usedB = [Math]::Max(0, $totB - $freeB)
    $pct   = [Math]::Round(($usedB * 100.0) / $totB, 1)
    $disksArray += @{
        name           = $d.DeviceID
        type           = if ($d.FileSystem) { $d.FileSystem } else { "NTFS" }
        mount          = "$($d.DeviceID)\"
        totalBytes     = $totB
        usedBytes      = $usedB
        availableBytes = $freeB
        usedPercent    = [Math]::Min(100, [Math]::Max(0, $pct))
    }
}

# 5. Network Interfaces
$ifacesArray = @()
$seenIf = @{}
$netStats = Get-NetAdapterStatistics -ErrorAction SilentlyContinue
$netRates = Get-CimInstance -ClassName Win32_PerfFormattedData_Tcpip_NetworkInterface -ErrorAction SilentlyContinue
$rateByName = @{}
foreach ($nr in $netRates) {
    $rateByName[$nr.Name] = $nr
}

foreach ($ns in $netStats) {
    $ifName = $ns.Name
    if ([string]::IsNullOrWhiteSpace($ifName) -or $seenIf.ContainsKey($ifName)) { continue }
    $seenIf[$ifName] = $true
    $rxRate = 0
    $txRate = 0
    $rateKey = $ifName -replace '[/#()]', '_'
    if ($rateByName.ContainsKey($rateKey)) {
        $rxRate = [int64][Math]::Floor([Math]::Max(0, [double]$rateByName[$rateKey].BytesReceivedPersec))
        $txRate = [int64][Math]::Floor([Math]::Max(0, [double]$rateByName[$rateKey].BytesSentPersec))
    }
    $ifacesArray += @{
        name                  = $ifName
        receivedBytes         = [int64][Math]::Max(0, $ns.ReceivedBytes)
        sentBytes             = [int64][Math]::Max(0, $ns.SentBytes)
        receiveBytesPerSecond = $rxRate
        sendBytesPerSecond    = $txRate
        rxPackets             = [int64][Math]::Max(0, $ns.ReceivedUnicastPackets)
        txPackets             = [int64][Math]::Max(0, $ns.SentUnicastPackets)
    }
}

$networkObj = @{ interfaces = $ifacesArray }
if ($ifacesArray.Count -gt 0) {
    $networkObj.defaultInterface = $ifacesArray[0].name
}

# 6. Assemble NeoServer JSON v1 Document
$unixTs = [Math]::Round(([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() / 1000.0), 3)
$payload = [ordered]@{
    version       = 1
    timestamp     = $unixTs
    hostname      = $HostnameOverride
    os            = $osDisplay
    uptimeSeconds = $uptimeSeconds
    cpu           = $cpuObj
    memory        = $memObj
    disks         = $disksArray
    network       = $networkObj
}

$jsonBody = $payload | ConvertTo-Json -Depth 6 -Compress
$utf8Bytes = [System.Text.Encoding]::UTF8.GetBytes($jsonBody)

$headers = @{
    "Authorization" = "Bearer $BearerToken"
    "Content-Type"  = "application/json; charset=utf-8"
}

$resp = Invoke-RestMethod -Uri $GatewayUrl -Method Post -Headers $headers -Body $utf8Bytes -TimeoutSec $TimeoutSeconds
Write-Verbose "Pushed $($utf8Bytes.Length) bytes -> $($resp | ConvertTo-Json -Compress)"
