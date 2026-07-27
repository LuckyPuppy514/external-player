[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $EvidenceDirectory,
    [Parameter(Mandatory)]
    [string] $SamplePath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$playerPath = 'D:\Apps\MPV-WebLab\mpvnet.exe'
$serverScript = 'D:\AI\workshop\MPV网页端\external-player\tools\serve-local-sample.mjs'
$nodePath = (Get-Command node.exe -ErrorAction Stop).Source
$logPath = Join-Path $EvidenceDirectory 'mpv-direct.log'
$rawLogPath = Join-Path $EvidenceDirectory 'mpv-direct.raw.log'

function Save-SanitizedLog {
    if (-not (Test-Path -LiteralPath $rawLogPath -PathType Leaf)) {
        return
    }

    $rawLog = Get-Content -Raw -LiteralPath $rawLogPath
    $sanitizedLog = [regex]::Replace(
        $rawLog,
        'https?://\S+',
        '[REDACTED_URL]',
        [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
    )
    $sanitizedLog = [regex]::Replace(
        $sanitizedLog,
        '(?im)(cookie|authorization|token|access_token|http-header-fields|ytdl-raw-options)\s*[:=]\s*[^\r\n]+',
        '$1=[REDACTED]'
    )
    [System.IO.File]::WriteAllText(
        $logPath,
        $sanitizedLog,
        [System.Text.UTF8Encoding]::new($false)
    )
    [System.IO.File]::Delete($rawLogPath)
}

if (-not (Test-Path -LiteralPath $playerPath -PathType Leaf) -or
    -not (Test-Path -LiteralPath $SamplePath -PathType Leaf) -or
    -not (Test-Path -LiteralPath $serverScript -PathType Leaf)) {
    throw 'Direct WebLab MPV diagnostic prerequisites are unavailable.'
}
if (@(Get-Process -Name 'mpvnet' -ErrorAction SilentlyContinue).Count -ne 0) {
    throw 'An MPV process is already running; direct diagnostic would be ambiguous.'
}

$listener = [System.Net.Sockets.TcpListener]::new(
    [System.Net.IPAddress]::Loopback,
    0
)
$listener.Start()
$port = ([System.Net.IPEndPoint] $listener.LocalEndpoint).Port
$listener.Stop()
$serverProcess = Start-Process `
    -FilePath $nodePath `
    -ArgumentList @($serverScript, $port, $SamplePath) `
    -WindowStyle Hidden `
    -PassThru
Start-Sleep -Milliseconds 300

foreach ($existingLogPath in @($logPath, $rawLogPath)) {
    if (Test-Path -LiteralPath $existingLogPath -PathType Leaf) {
        [System.IO.File]::Delete($existingLogPath)
    }
}

$startInfo = [System.Diagnostics.ProcessStartInfo]::new()
$startInfo.FileName = $playerPath
$startInfo.UseShellExecute = $false
$startInfo.CreateNoWindow = $true
$arguments = @(
    '--no-config',
    '--vo=null',
    '--ao=null',
    '--frames=1',
    '--force-window=no',
    "--log-file=$rawLogPath",
    '--msg-level=all=v',
    "http://127.0.0.1:$port/sample.mp4"
)
foreach ($argument in $arguments) {
    [void] $startInfo.ArgumentList.Add($argument)
}

$playerProcess = $null
try {
    $playerProcess = [System.Diagnostics.Process]::Start($startInfo)
    $mediaLoaded = $false
    $deadline = [DateTime]::UtcNow.AddSeconds(10)
    do {
        Start-Sleep -Milliseconds 100
        if (Test-Path -LiteralPath $rawLogPath -PathType Leaf) {
            $currentLog = Get-Content -Raw -LiteralPath $rawLogPath
            $mediaLoaded = (
                $currentLog -match 'first video frame after restart shown' -and
                $currentLog -match 'playback restart complete'
            )
        }
        if ($mediaLoaded -or $playerProcess.HasExited) {
            break
        }
    }
    while ([DateTime]::UtcNow -lt $deadline)

    if (-not $playerProcess.HasExited) {
        $running = Get-Process -Id $playerProcess.Id -ErrorAction SilentlyContinue
        if ($null -ne $running -and $running.Path -ceq $playerPath) {
            Stop-Process -Id $playerProcess.Id -ErrorAction SilentlyContinue
            [void] $playerProcess.WaitForExit(5000)
        }
    }

    $logText = if (Test-Path -LiteralPath $rawLogPath -PathType Leaf) {
        Get-Content -Raw -LiteralPath $rawLogPath
    } else {
        ''
    }
    $errorTerms = ([regex]::Matches(
        $logText,
        '(?im)error|failed|cannot|unable|no file|decoder')).Count
    $frameMarkers = ([regex]::Matches(
        $logText,
        '(?i)first video frame after restart shown|playback restart complete')).Count
    Save-SanitizedLog
    $result = [pscustomobject]@{
        Test = 'isolated MPV.NET direct local sample diagnostic'
        MediaLoaded = $mediaLoaded
        ProcessExitedAfterCleanup = $playerProcess.HasExited
        LogExists = (Test-Path -LiteralPath $logPath -PathType Leaf)
        ErrorTerms = $errorTerms
        FrameMarkers = $frameMarkers
        SensitiveArgumentsRecorded = $false
    }
    $result | Export-Csv `
        -NoTypeInformation `
        -Encoding UTF8 `
        -LiteralPath (Join-Path $EvidenceDirectory 'mpv-direct-result.csv')
    if (-not $mediaLoaded -or $frameMarkers -lt 2) {
        throw 'Isolated MPV.NET did not reach a rendered local media frame.'
    }
    $result
}
finally {
    Save-SanitizedLog
    if ($null -ne $serverProcess -and -not $serverProcess.HasExited) {
        $serverInfo = Get-Process -Id $serverProcess.Id -ErrorAction SilentlyContinue
        if ($null -ne $serverInfo -and $serverInfo.Path -ceq $nodePath) {
            Stop-Process -Id $serverProcess.Id -ErrorAction SilentlyContinue
        }
    }
    if ($null -ne $playerProcess) {
        $playerProcess.Dispose()
    }
}
