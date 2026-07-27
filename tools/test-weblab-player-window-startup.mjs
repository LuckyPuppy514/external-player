import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { gzipSync } from 'node:zlib';

const deployedHandler = process.env.MPV_WEBLAB_HANDLER_PATH ||
    'D:\\Apps\\MPV-WebLab\\url-scheme-handler-lab\\url-scheme-handler-lab.exe';
if (!fs.existsSync(deployedHandler)) {
    throw new Error('WebLab handler test artifact is unavailable');
}

const tempRoot = fs.mkdtempSync(path.join(
    os.tmpdir(),
    'mpv-weblab-window-startup-'));
const simulatedWebLab = path.join(tempRoot, 'MPV-WebLab');
const handlerDirectory = path.join(
    simulatedWebLab,
    'url-scheme-handler-lab');
const handlerPath = path.join(
    handlerDirectory,
    'url-scheme-handler-lab.exe');
const recorderSourceDirectory = path.join(tempRoot, 'startup-recorder-source');
const recorderDirectory = path.join(simulatedWebLab, 'startup-recorder');
const recorderPath = path.join(recorderDirectory, 'startup-recorder.exe');
const recordPath = path.join(tempRoot, 'startup.json');

const projectSource = `<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <OutputType>Exe</OutputType>
    <TargetFramework>net8.0</TargetFramework>
    <ImplicitUsings>enable</ImplicitUsings>
    <Nullable>enable</Nullable>
    <AssemblyName>startup-recorder</AssemblyName>
  </PropertyGroup>
</Project>
`;
const programSource = `using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;

var recordPath = Environment.GetEnvironmentVariable(
    "MPV_WEBLAB_STARTUP_RECORD_PATH");
if (string.IsNullOrWhiteSpace(recordPath)) {
    return 2;
}

NativeMethods.GetStartupInfoW(out var startupInfo);
File.WriteAllText(
    recordPath,
    JsonSerializer.Serialize(new {
        useShowWindow = (startupInfo.dwFlags & 1U) != 0,
        showWindow = startupInfo.wShowWindow,
        argumentCount = args.Length,
    }),
    new UTF8Encoding(encoderShouldEmitUTF8Identifier: false));
return 0;

[StructLayout(LayoutKind.Sequential)]
internal struct StartupInfo {
    public uint cb;
    public IntPtr lpReserved;
    public IntPtr lpDesktop;
    public IntPtr lpTitle;
    public uint dwX;
    public uint dwY;
    public uint dwXSize;
    public uint dwYSize;
    public uint dwXCountChars;
    public uint dwYCountChars;
    public uint dwFillAttribute;
    public uint dwFlags;
    public ushort wShowWindow;
    public ushort cbReserved2;
    public IntPtr lpReserved2;
    public IntPtr hStdInput;
    public IntPtr hStdOutput;
    public IntPtr hStdError;
}

internal static class NativeMethods {
    [DllImport("kernel32.dll")]
    internal static extern void GetStartupInfoW(out StartupInfo startupInfo);
}
`;

function waitForFile(filePath, timeoutMilliseconds) {
    const deadline = Date.now() + timeoutMilliseconds;
    const waitBuffer = new Int32Array(new SharedArrayBuffer(4));
    while (!fs.existsSync(filePath) && Date.now() < deadline) {
        Atomics.wait(waitBuffer, 0, 0, 50);
    }
}

function cleanup() {
    const waitBuffer = new Int32Array(new SharedArrayBuffer(4));
    let lastError;
    for (let attempt = 0; attempt < 120; attempt++) {
        try {
            fs.rmSync(tempRoot, { recursive: true, force: true });
            return;
        } catch (error) {
            lastError = error;
            if (error.code !== 'EPERM' && error.code !== 'EBUSY') {
                throw error;
            }
            Atomics.wait(waitBuffer, 0, 0, 100);
        }
    }
    throw lastError;
}

try {
    fs.mkdirSync(handlerDirectory, { recursive: true });
    fs.mkdirSync(recorderSourceDirectory, { recursive: true });
    fs.copyFileSync(deployedHandler, handlerPath);
    const projectPath = path.join(
        recorderSourceDirectory,
        'StartupRecorder.csproj');
    fs.writeFileSync(projectPath, projectSource, 'utf8');
    fs.writeFileSync(
        path.join(recorderSourceDirectory, 'Program.cs'),
        programSource,
        'utf8');

    const build = spawnSync('dotnet', [
        'publish',
        projectPath,
        '--configuration',
        'Release',
        '--runtime',
        'win-x64',
        '--self-contained',
        'true',
        '-p:PublishSingleFile=true',
        '-p:DebugType=None',
        '--output',
        recorderDirectory,
    ], {
        encoding: 'utf8',
        windowsHide: true,
        env: {
            ...process.env,
            DOTNET_CLI_TELEMETRY_OPTOUT: '1',
            DOTNET_NOLOGO: '1',
        },
        timeout: 120_000,
    });
    if (build.error || build.status !== 0 || !fs.existsSync(recorderPath)) {
        throw new Error('startup recorder fixture build failed');
    }

    fs.writeFileSync(
        path.join(handlerDirectory, 'config.json'),
        JSON.stringify({
            is_registry_added: false,
            apps: [{ name: 'MPVNET', path: recorderPath }],
        }),
        'utf8');

    const pageUrl = 'https://example.invalid/weblab-window-startup';
    const payload = gzipSync(Buffer.from(JSON.stringify(pageUrl), 'utf8'))
        .toString('base64');
    const request = `ush-weblab://MPVNET?${encodeURIComponent(payload)}`;
    const result = spawnSync(handlerPath, ['run', request], {
        encoding: 'utf8',
        windowsHide: true,
        env: {
            SystemRoot: process.env.SystemRoot,
            WINDIR: process.env.WINDIR,
            TEMP: tempRoot,
            TMP: tempRoot,
            MPV_WEBLAB_STARTUP_RECORD_PATH: recordPath,
        },
        timeout: 10_000,
    });
    if (result.error || result.status !== 0) {
        throw new Error('WebLab handler rejected the startup recorder');
    }
    waitForFile(recordPath, 5_000);
    if (!fs.existsSync(recordPath)) {
        throw new Error('startup recorder did not produce a result');
    }

    const recorded = JSON.parse(fs.readFileSync(recordPath, 'utf8'));
    if (recorded.argumentCount !== 1) {
        throw new Error('handler changed the URL-only argument count');
    }
    if (recorded.useShowWindow && recorded.showWindow === 0) {
        throw new Error('handler started the player with a hidden window state');
    }

    const output = `${result.stdout || ''}\n${result.stderr || ''}`;
    if (/https?:\/\/|ush-weblab:\/\//i.test(output)) {
        throw new Error('handler startup test output exposed request details');
    }
} finally {
    cleanup();
}

console.log('WebLab player normal window startup passed');
