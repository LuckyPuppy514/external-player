[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $EvidenceDirectory,
    [Parameter(Mandatory)]
    [string] $SamplePath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$configPath = 'D:\Apps\MPV-WebLab\url-scheme-handler-lab\config.json'
$handlerPath = 'D:\Apps\MPV-WebLab\url-scheme-handler-lab\url-scheme-handler-lab.exe'
$expectedPlayerPath = 'D:\Apps\MPV-WebLab\mpvnet.exe'
$serverScript = 'D:\AI\workshop\MPV网页端\external-player\tools\serve-local-sample.mjs'

if (-not (Test-Path -LiteralPath $EvidenceDirectory -PathType Container) -or
    -not (Test-Path -LiteralPath $SamplePath -PathType Leaf) -or
    -not (Test-Path -LiteralPath $handlerPath -PathType Leaf) -or
    -not (Test-Path -LiteralPath $serverScript -PathType Leaf)) {
    throw 'WebLab MPV launch prerequisites are unavailable.'
}

$config = Get-Content -Raw -LiteralPath $configPath | ConvertFrom-Json
$apps = @($config.apps | Where-Object name -ceq 'MPVNET')
if ($apps.Count -ne 1 -or $apps[0].path -cne $expectedPlayerPath) {
    throw 'WebLab config does not target the isolated MPV.NET copy.'
}

$existing = @(Get-Process -Name 'mpvnet','url-scheme-handler-lab' -ErrorAction SilentlyContinue)
if ($existing.Count -ne 0) {
    throw 'An isolated MPV process is already running; launch evidence would be ambiguous.'
}

$sample = Get-Item -LiteralPath $SamplePath
$sampleHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $SamplePath).Hash
$listener = [System.Net.Sockets.TcpListener]::new(
    [System.Net.IPAddress]::Loopback,
    0
)
$listener.Start()
$port = ([System.Net.IPEndPoint] $listener.LocalEndpoint).Port
$listener.Stop()

$nodePath = (Get-Command node.exe -ErrorAction Stop).Source
$serverProcess = $null
$playerObserved = $false
$shellSucceeded = $false
$startedAt = Get-Date

if (-not ([System.Management.Automation.PSTypeName] 'WebLabNativeShell').Type) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class WebLabNativeShell {
    [DllImport("shell32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr ShellExecute(
        IntPtr window, string operation, string file, string parameters,
        string directory, int showCommand);
    public static long OpenHidden(string target) => ShellExecute(
        IntPtr.Zero, "open", target, null, null, 0).ToInt64();
}
'@
}

try {
    $serverProcess = Start-Process `
        -FilePath $nodePath `
        -ArgumentList @($serverScript, $port, $SamplePath) `
        -WindowStyle Hidden `
        -PassThru
    Start-Sleep -Milliseconds 300

    $pageUrl = "http://127.0.0.1:$port/sample.mp4"
    $decodedPayload = '"' + $pageUrl + '"'
    $payloadBytes = [System.Text.Encoding]::UTF8.GetBytes($decodedPayload)
    $memory = [System.IO.MemoryStream]::new()
    $gzip = [System.IO.Compression.GZipStream]::new(
        $memory,
        [System.IO.Compression.CompressionLevel]::Optimal,
        $true
    )
    try {
        $gzip.Write($payloadBytes, 0, $payloadBytes.Length)
    }
    finally {
        $gzip.Dispose()
    }
    $encodedPayload = [Convert]::ToBase64String($memory.ToArray())
    $memory.Dispose()
    $protocolUri = 'ush-weblab://MPVNET?' + [Uri]::EscapeDataString($encodedPayload)
    $shellSucceeded = [WebLabNativeShell]::OpenHidden($protocolUri) -gt 32

    $deadline = [DateTime]::UtcNow.AddSeconds(20)
    do {
        $player = @(Get-Process -Name 'mpvnet' -ErrorAction SilentlyContinue)
        $playerObserved = $player.Count -gt 0
        if ($playerObserved) {
            break
        }
        Start-Sleep -Milliseconds 200
    }
    while ([DateTime]::UtcNow -lt $deadline)

    if (-not $shellSucceeded -or -not $playerObserved) {
        throw "WebLab MPV launch failed (shell=$shellSucceeded player=$playerObserved)."
    }

    $playerPath = [string] $player[0].Path
    [pscustomobject]@{
        Test = 'ush-weblab to isolated MPV.NET with local sample'
        StartedAt = $startedAt.ToUniversalTime().ToString('o')
        CompletedAt = (Get-Date).ToUniversalTime().ToString('o')
        ShellDispatchSucceeded = $shellSucceeded
        MpvnetProcessObserved = $playerObserved
        MpvnetPathMatches = ($playerPath -ceq $expectedPlayerPath)
        SampleBytes = $sample.Length
        SampleSHA256 = $sampleHash
        SensitiveArgumentsRecorded = $false
    } | Export-Csv `
        -NoTypeInformation `
        -Encoding UTF8 `
        -LiteralPath (Join-Path $EvidenceDirectory 'mpv-launch.csv')
}
finally {
    if ($null -ne $serverProcess -and -not $serverProcess.HasExited) {
        $serverInfo = Get-Process -Id $serverProcess.Id -ErrorAction SilentlyContinue
        if ($null -ne $serverInfo -and $serverInfo.Path -ceq $nodePath) {
            Stop-Process -Id $serverProcess.Id -ErrorAction SilentlyContinue
        }
    }
}
