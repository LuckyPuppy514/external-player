[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $EvidenceDirectory,
    [Parameter(Mandatory)]
    [string] $PageUrl,
    [switch] $ValidateOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$playerPath = 'D:\Apps\MPV-WebLab\mpvnet.exe'
$pageKind = if ($PageUrl -match '^https://live\.bilibili\.com/\d+$') {
    'live'
} elseif ($PageUrl -match '^https://www\.bilibili\.com/video/BV[A-Za-z0-9]+/$') {
    'vod'
} elseif ($PageUrl -match '^https://www\.bilibili\.com/video/BV[A-Za-z0-9]+/\?p=[1-9]\d*$') {
    'vod'
} else {
    throw 'Expected one stable public Bilibili video or live room URL.'
}
if ($ValidateOnly) {
    Write-Output 'WebLab public page URL validation passed'
    return
}
$rawLogPath = Join-Path $EvidenceDirectory "weblab-public-$pageKind.raw.log"
$safeLogPath = Join-Path $EvidenceDirectory "weblab-public-$pageKind.log"
$resultPath = Join-Path $EvidenceDirectory "weblab-public-$pageKind-result.json"
if (-not (Test-Path -LiteralPath $EvidenceDirectory -PathType Container) -or
    -not (Test-Path -LiteralPath $playerPath -PathType Leaf)) {
    throw 'Public WebLab diagnostic prerequisites are unavailable.'
}
if (@(Get-Process -Name 'mpvnet' -ErrorAction SilentlyContinue).Count -ne 0) {
    throw 'An MPV.NET process is already running; diagnostic evidence would be ambiguous.'
}

foreach ($oldPath in @($rawLogPath, $safeLogPath, $resultPath)) {
    if (Test-Path -LiteralPath $oldPath -PathType Leaf) {
        [System.IO.File]::Delete($oldPath)
    }
}

function Save-SanitizedLog {
    if (-not (Test-Path -LiteralPath $rawLogPath -PathType Leaf)) {
        return ''
    }

    $rawText = Get-Content -Raw -LiteralPath $rawLogPath
    $safeText = [regex]::Replace(
        $rawText,
        'https?://\S+',
        '[REDACTED_URL]',
        [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
    )
    $safeText = [regex]::Replace(
        $safeText,
        '(?im)(cookie|authorization|token|access_token|http-header-fields|ytdl-raw-options)\s*[:=]\s*[^\r\n]+',
        '$1=[REDACTED]'
    )
    [System.IO.File]::WriteAllText(
        $safeLogPath,
        $safeText,
        [System.Text.UTF8Encoding]::new($false)
    )
    [System.IO.File]::Delete($rawLogPath)
    return $safeText
}

$startInfo = [System.Diagnostics.ProcessStartInfo]::new()
$startInfo.FileName = $playerPath
$startInfo.WorkingDirectory = Split-Path -Parent $playerPath
$startInfo.UseShellExecute = $false
$startInfo.CreateNoWindow = $true
foreach ($argument in @(
    "--log-file=$rawLogPath",
    '--msg-level=all=v',
    '--vo=null',
    '--ao=null',
    '--force-window=no',
    '--idle=no',
    '--keep-open=no',
    $PageUrl
)) {
    [void] $startInfo.ArgumentList.Add($argument)
}

$playerProcess = $null
$safeLog = ''
try {
    $playerProcess = [System.Diagnostics.Process]::Start($startInfo)
    $deadline = [DateTime]::UtcNow.AddSeconds(45)
    do {
        Start-Sleep -Milliseconds 200
        if (Test-Path -LiteralPath $rawLogPath -PathType Leaf) {
            $currentLog = Get-Content -Raw -LiteralPath $rawLogPath
            if ($currentLog -match 'playback restart complete' -or
                $currentLog -match 'finished playback' -or
                $currentLog -match 'youtube-dl failed' -or
                $currentLog -match 'Failed to recognize file format') {
                break
            }
        }
    }
    while (-not $playerProcess.HasExited -and [DateTime]::UtcNow -lt $deadline)

    if (-not $playerProcess.HasExited) {
        $running = Get-Process -Id $playerProcess.Id -ErrorAction SilentlyContinue
        if ($null -ne $running -and $running.Path -ceq $playerPath) {
            Stop-Process -Id $playerProcess.Id -ErrorAction SilentlyContinue
            [void] $playerProcess.WaitForExit(5000)
        }
    }

    $safeLog = Save-SanitizedLog
    $result = [ordered]@{
        Test = 'isolated WebLab public Bilibili page diagnostic'
        PageKind = $pageKind
        YtdlHookSeen = ($safeLog -match '\[ytdl_hook\]')
        YtdlpInvoked = ($safeLog -match '(?i)yt-dlp')
        YtdlSucceeded = ($safeLog -match '\[ytdl_hook\].*youtube-dl succeeded')
        PlaybackRestarted = ($safeLog -match 'playback restart complete')
        VideoTrackSeen = ($safeLog -match 'Video --vid=')
        AudioTrackSeen = ($safeLog -match 'Audio --aid=')
        YtdlFailureCount = ([regex]::Matches(
            $safeLog,
            '(?im)^\[[^\r\n]+\]\[ytdl_hook\].*(?:youtube-dl failed|ERROR:|yt-dlp.*(?:error|failed)).*$')).Count
        ConfigOptionErrors = ([regex]::Matches(
            $safeLog,
            '(?im)setting option .* failed')).Count
        ConfigParsingStopped = ($safeLog -match 'too many errors, stopping')
        SensitiveArgumentsRecorded = $false
        RawLogRemoved = (-not (Test-Path -LiteralPath $rawLogPath))
        ProcessExitedAfterCleanup = $playerProcess.HasExited
    }
    [System.IO.File]::WriteAllText(
        $resultPath,
        ($result | ConvertTo-Json),
        [System.Text.UTF8Encoding]::new($false)
    )
    $result | ConvertTo-Json
}
finally {
    if (Test-Path -LiteralPath $rawLogPath -PathType Leaf) {
        [void] (Save-SanitizedLog)
    }
    if ($null -ne $playerProcess) {
        $playerProcess.Dispose()
    }
}
