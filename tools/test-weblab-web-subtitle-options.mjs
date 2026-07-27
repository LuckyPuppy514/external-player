import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const playerRoot = 'D:\\Apps\\MPV-WebLab';
const deployedConfigPath = path.join(
    playerRoot,
    'portable_config',
    'mpv.conf');
const probePath = fileURLToPath(new URL(
    './mpv-config-probe/bin/Release/net9.0/mpv-config-probe.exe',
    import.meta.url));
const fixtureDirectory = fileURLToPath(new URL(
    './fixtures/weblab-subtitles',
    import.meta.url));
const samplePath = fileURLToPath(new URL(
    '../../recovery-state/protocol-lab-C-20260725-152000/sample-5s.mp4',
    import.meta.url));

// bin/ 与 obj/ 是可丢弃的构建产物，缺失时按需重建，
// 这样清理构建缓存不会让回归假性失败。
if (!fs.existsSync(probePath)) {
    const probeProject = fileURLToPath(new URL(
        './mpv-config-probe/mpv-config-probe.csproj',
        import.meta.url));
    spawnSync(
        'dotnet',
        ['build', probeProject, '-c', 'Release', '-v', 'q', '--nologo'],
        { encoding: 'utf8', windowsHide: true });
}

for (const requiredPath of [
    deployedConfigPath,
    probePath,
    fixtureDirectory,
    samplePath,
]) {
    if (!fs.existsSync(requiredPath)) {
        throw new Error('WebLab subtitle option test prerequisite is unavailable');
    }
}

const deployedConfig = fs.readFileSync(deployedConfigPath, 'utf8');
if (!/^\s*sub-visibility\s*=\s*yes\s*$/im.test(deployedConfig) ||
    !/^\s*sub-auto\s*=\s*all\s*$/im.test(deployedConfig)) {
    throw new Error('WebLab does not expose recognized subtitle tracks');
}
// 2026-07-27 更正：旧断言认的是 `ytdl-raw-options = sub-langs=[all,…]`，
// 但那个写法 mpv 解析不出参数（实测 yt-dlp 命令行里没有 sub-langs），
// 排除弹幕轨从未生效。生效写法是 -append 形式（值内逗号不再被当作分隔符）。
if (!/^\s*ytdl-raw-options-append\s*=\s*sub-langs=all,-danmaku,-live_chat\s*$/im
    .test(deployedConfig)) {
    throw new Error('WebLab does not request public website subtitles safely');
}

const evidenceDirectory = fs.mkdtempSync(path.join(
    os.tmpdir(),
    'mpv-weblab-subtitle-options-'));

function cleanup() {
    const waitBuffer = new Int32Array(new SharedArrayBuffer(4));
    let lastError;
    for (let attempt = 0; attempt < 120; attempt++) {
        try {
            fs.rmSync(evidenceDirectory, { recursive: true, force: true });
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
    const result = spawnSync(probePath, [
        fixtureDirectory,
        samplePath,
        evidenceDirectory,
    ], {
        cwd: playerRoot,
        encoding: 'utf8',
        windowsHide: true,
        timeout: 60_000,
        env: {
            ...process.env,
            PATH: `${playerRoot};${process.env.PATH || ''}`,
        },
    });
    if (result.error || result.status !== 0) {
        throw new Error('WebLab subtitle option config probe failed');
    }

    const summary = JSON.parse(String(result.stdout || '').trim());
    if (!summary.FileLoaded ||
        summary.InitError !== 0 ||
        summary.CommandError !== 0 ||
        summary.ConfigOptionErrors !== 0 ||
        summary.ConfigParsingStopped ||
        summary.SensitiveArgumentsRecorded ||
        !summary.RawLogRemoved) {
        throw new Error('WebLab subtitle option config probe was not clean');
    }

    const output = `${result.stdout || ''}\n${result.stderr || ''}`;
    if (/https?:\/\/|cookie|authorization|token/i.test(output)) {
        throw new Error('WebLab subtitle option test output exposed request details');
    }
} finally {
    cleanup();
}

console.log('WebLab public website subtitle options passed');
