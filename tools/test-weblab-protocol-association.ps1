[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $EvidenceDirectory
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$protocolRoot = 'Registry::HKEY_CURRENT_USER\Software\Classes\ush-weblab'
$protocolCommand = Join-Path $protocolRoot 'shell\open\command'
$handlerPath = 'D:\Apps\MPV-WebLab\url-scheme-handler-lab\url-scheme-handler-lab.exe'
$recorderPath = 'D:\Apps\MPV-WebLab\url-scheme-handler-lab\argv-recorder.exe'
$configPath = 'D:\Apps\MPV-WebLab\url-scheme-handler-lab\config.json'
$expectedCommand = "`"$handlerPath`" run `"%1`""

if (-not ([System.Management.Automation.PSTypeName] 'WebLabNativeShell').Type) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class WebLabNativeShell
{
    private const uint AssociationChanged = 0x08000000;
    private const uint IdList = 0x0000;
    private const int HideWindow = 0;

    [DllImport("shell32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr ShellExecute(
        IntPtr window,
        string operation,
        string file,
        string parameters,
        string directory,
        int showCommand);

    [DllImport("shell32.dll")]
    private static extern void SHChangeNotify(
        uint eventId,
        uint flags,
        IntPtr item1,
        IntPtr item2);

    public static long OpenHidden(string target)
    {
        return ShellExecute(
            IntPtr.Zero,
            "open",
            target,
            null,
            null,
            HideWindow).ToInt64();
    }

    public static void NotifyAssociationChanged()
    {
        SHChangeNotify(
            AssociationChanged,
            IdList,
            IntPtr.Zero,
            IntPtr.Zero);
    }
}
'@
}

if (-not (Test-Path -LiteralPath $EvidenceDirectory -PathType Container)) {
    throw 'Evidence directory is unavailable.'
}
if (-not (Test-Path -LiteralPath $protocolRoot) -or
    -not (Test-Path -LiteralPath $protocolCommand)) {
    throw 'The isolated WebLab protocol is unavailable.'
}
if ((Get-Item -LiteralPath $protocolCommand).GetValue('') -cne $expectedCommand) {
    throw 'The isolated WebLab protocol command does not match the expected handler.'
}
if (-not (Test-Path -LiteralPath $handlerPath -PathType Leaf) -or
    -not (Test-Path -LiteralPath $recorderPath -PathType Leaf)) {
    throw 'The isolated WebLab test executables are unavailable.'
}

$config = Get-Content -Raw -LiteralPath $configPath | ConvertFrom-Json
$app = @($config.apps | Where-Object name -ceq 'MPVNET')
if ($app.Count -ne 1 -or $app[0].path -cne $recorderPath) {
    throw 'WebLab config is not isolated to argv-recorder.'
}

$existingProcesses = @(
    Get-Process -Name 'mpvnet', 'url-scheme-handler-lab', 'argv-recorder' `
        -ErrorAction SilentlyContinue
)
if ($existingProcesses.Count -ne 0) {
    throw 'A relevant process is already running; the smoke result would be ambiguous.'
}

$pageUrl = 'https://example.invalid/weblab-protocol-smoke?case=synthetic'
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

$labDirectory = Split-Path -Parent $recorderPath
$armPath = Join-Path $labDirectory 'protocol-smoke.arm'
$receiptPath = Join-Path $labDirectory 'protocol-smoke-receipt.json'
$handlerArmPath = Join-Path $labDirectory 'handler-protocol-smoke.arm'
$handlerReceiptPath = Join-Path `
    $labDirectory `
    'handler-protocol-smoke-receipt.json'
if ((Test-Path -LiteralPath $armPath) -or
    (Test-Path -LiteralPath $receiptPath) -or
    (Test-Path -LiteralPath $handlerArmPath) -or
    (Test-Path -LiteralPath $handlerReceiptPath)) {
    throw 'A WebLab sanitized smoke file already exists.'
}

$receiptSeen = $false
$exactArgumentPreserved = $false
$handlerReceiptSeen = $false
$handlerAccepted = $false
$handlerStage = 'unavailable'
$mpvnetSeen = $false
$shellDispatchSucceeded = $false
$startedAt = Get-Date

try {
    [System.IO.File]::WriteAllBytes($armPath, [byte[]]::new(0))
    [System.IO.File]::WriteAllBytes($handlerArmPath, [byte[]]::new(0))
    [WebLabNativeShell]::NotifyAssociationChanged()
    $shellResult = [WebLabNativeShell]::OpenHidden($protocolUri)
    $shellDispatchSucceeded = $shellResult -gt 32

    $receiptDeadline = [DateTime]::UtcNow.AddSeconds(10)
    do {
        if (@(Get-Process -Name 'mpvnet' -ErrorAction SilentlyContinue).Count -gt 0) {
            $mpvnetSeen = $true
        }
        $receiptSeen = Test-Path -LiteralPath $receiptPath -PathType Leaf
        $handlerReceiptSeen = Test-Path `
            -LiteralPath $handlerReceiptPath `
            -PathType Leaf
        if ($receiptSeen -and $handlerReceiptSeen) {
            break
        }
        Start-Sleep -Milliseconds 50
    }
    while ([DateTime]::UtcNow -lt $receiptDeadline)

    if ($receiptSeen) {
        $receiptText = Get-Content -Raw -LiteralPath $receiptPath
        if ($receiptText -match 'https?://|example\.invalid|weblab-protocol-smoke') {
            throw 'The sanitized smoke receipt exposed request details.'
        }
        $receipt = $receiptText | ConvertFrom-Json
        $exactArgumentPreserved = (
            $receipt.argumentCount -eq 1 -and
            $receipt.exactSyntheticArgument -eq $true
        )
    }
    if ($handlerReceiptSeen) {
        $handlerReceiptText = Get-Content -Raw -LiteralPath $handlerReceiptPath
        if ($handlerReceiptText -match 'https?://|ush-weblab|MPVNET|\?.+') {
            throw 'The sanitized handler receipt exposed request details.'
        }
        $handlerReceipt = $handlerReceiptText | ConvertFrom-Json
        $handlerAccepted = $handlerReceipt.outcome -ceq 'accepted'
        $handlerStage = [string] $handlerReceipt.stage
    }

    for ($index = 0; $index -lt 20; $index++) {
        if (@(Get-Process -Name 'mpvnet' -ErrorAction SilentlyContinue).Count -gt 0) {
            $mpvnetSeen = $true
        }
        Start-Sleep -Milliseconds 25
    }
}
finally {
    [System.IO.File]::Delete($armPath)
    [System.IO.File]::Delete($receiptPath)
    [System.IO.File]::Delete($handlerArmPath)
    [System.IO.File]::Delete($handlerReceiptPath)
}

if (-not $shellDispatchSucceeded -or
    -not $handlerReceiptSeen -or
    -not $handlerAccepted -or
    -not $receiptSeen -or
    -not $exactArgumentPreserved -or
    $mpvnetSeen) {
    throw "Background protocol smoke failed (shell=$shellDispatchSucceeded handler=$handlerAccepted stage=$handlerStage receipt=$receiptSeen exact=$exactArgumentPreserved mpvnet=$mpvnetSeen)."
}

$deadline = [DateTime]::UtcNow.AddSeconds(5)
do {
    $remainingProcesses = @(
        Get-Process -Name 'url-scheme-handler-lab', 'argv-recorder' `
            -ErrorAction SilentlyContinue
    )
    if ($remainingProcesses.Count -eq 0) {
        break
    }
    Start-Sleep -Milliseconds 100
}
while ([DateTime]::UtcNow -lt $deadline)

$result = [pscustomobject]@{
    Test = 'ush-weblab Windows association to isolated recorder'
    StartedAt = $startedAt.ToUniversalTime().ToString('o')
    CompletedAt = (Get-Date).ToUniversalTime().ToString('o')
    AssociationCommandMatches = $true
    ShellDispatchSucceeded = $shellDispatchSucceeded
    HandlerReceiptObserved = $handlerReceiptSeen
    HandlerAccepted = $handlerAccepted
    HandlerStage = $handlerStage
    RecorderReceiptObserved = $receiptSeen
    ExactSingleArgumentPreserved = $exactArgumentPreserved
    MpvnetProcessObserved = $mpvnetSeen
    IsolatedProcessesRemaining = $remainingProcesses.Count
    SyntheticPayloadOnly = $true
    SensitiveArgumentsRecorded = $false
    TemporarySyntheticReceiptRemoved = (
        -not (Test-Path -LiteralPath $armPath) -and
        -not (Test-Path -LiteralPath $receiptPath) -and
        -not (Test-Path -LiteralPath $handlerArmPath) -and
        -not (Test-Path -LiteralPath $handlerReceiptPath)
    )
}

$result | Export-Csv `
    -NoTypeInformation `
    -Encoding UTF8 `
    -LiteralPath (Join-Path $EvidenceDirectory 'background-protocol-smoke.csv')

if ($remainingProcesses.Count -ne 0) {
    throw 'An isolated smoke-test process did not exit naturally.'
}

$result
