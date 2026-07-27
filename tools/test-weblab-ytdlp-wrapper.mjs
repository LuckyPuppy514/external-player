import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const projectDirectory = fileURLToPath(new URL('../', import.meta.url));
const wrapperProject = path.join(
    projectDirectory,
    'tools',
    'yt-dlp-weblab-wrapper',
    'YtDlpWebLabWrapper.csproj');
const recorderProject = path.join(
    projectDirectory,
    'tools',
    'argv-recorder',
    'ArgvRecorder.csproj');
const tempRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'mpv-weblab-ytdlp-wrapper-'));
const simulatedRoot = path.join(tempRoot, 'MPV-WebLab');
const wrapperDirectory = path.join(simulatedRoot, 'yt-dlp-weblab-wrapper');
const recorderDirectory = path.join(simulatedRoot, 'recorder');
const cookiePath = path.join(tempRoot, 'Downloads', 'MPV-WebLab', 'youtube-cookies.txt');
const bilibiliCookiePath = path.join(tempRoot, 'Downloads', 'MPV-WebLab', 'bilibili-cookies.txt');
const nodePath = path.join(tempRoot, 'runtime', 'node.exe');
const recordPath = path.join(tempRoot, 'argv.json');

function publish(project, output) {
    const result = spawnSync('dotnet', [
        'publish', project,
        '--configuration', 'Release',
        '--output', output,
        '--no-self-contained',
    ], {
        cwd: projectDirectory,
        encoding: 'utf8',
        windowsHide: true,
        timeout: 120_000,
    });
    if (result.status !== 0) {
        throw new Error('WebLab yt-dlp wrapper test build failed');
    }
}

function runWrapper(args) {
    fs.rmSync(recordPath, { force: true });
    const result = spawnSync(
        path.join(wrapperDirectory, 'yt-dlp-weblab-wrapper.exe'),
        args,
        {
            cwd: simulatedRoot,
            encoding: 'utf8',
            windowsHide: true,
            timeout: 10_000,
            env: {
                ...process.env,
                MPV_WEBLAB_ARGV_RECORD_PATH: recordPath,
            },
        });
    if (result.status !== 0 || !fs.existsSync(recordPath)) {
        throw new Error('WebLab yt-dlp wrapper process failed');
    }
    if (`${result.stdout || ''}${result.stderr || ''}` !== '') {
        throw new Error('WebLab yt-dlp wrapper exposed process details');
    }
    return JSON.parse(fs.readFileSync(recordPath, 'utf8'));
}

try {
    fs.mkdirSync(path.dirname(cookiePath), { recursive: true });
    fs.mkdirSync(path.dirname(nodePath), { recursive: true });
    fs.writeFileSync(cookiePath, 'synthetic-cookie-file', 'utf8');
    fs.writeFileSync(bilibiliCookiePath, 'synthetic-bilibili-cookie-file', 'utf8');
    fs.writeFileSync(nodePath, '', 'utf8');
    publish(recorderProject, recorderDirectory);
    publish(wrapperProject, wrapperDirectory);
    fs.writeFileSync(
        path.join(wrapperDirectory, 'config.json'),
        JSON.stringify({
            ytDlpPath: path.join(recorderDirectory, 'argv-recorder.exe'),
            youtubeCookiePath: cookiePath,
            bilibiliCookiePath,
            javaScriptRuntime: `node:${nodePath}`,
        }),
        'utf8');

    const commonArguments = ['--dump-single-json', '--no-warnings', '--'];
    const youtubeUrl = 'https://www.youtube.com/watch?v=synthetic-video';
    const youtubeArguments = runWrapper([...commonArguments, youtubeUrl]);
    assert.deepEqual([
        ...youtubeArguments.slice(0, 3),
        '<COOKIE_PATH>',
        ...youtubeArguments.slice(4),
    ], [
        '--dump-single-json',
        '--no-warnings',
        '--cookies',
        '<COOKIE_PATH>',
        '--js-runtimes',
        `node:${nodePath}`,
        '--',
        youtubeUrl,
    ]);
    assert.equal(
        fs.statSync(youtubeArguments[3]).ino,
        fs.statSync(cookiePath).ino);

    // B 站链接注入 B 站 cookies（不带 --js-runtimes，那是 YouTube 专用）。
    for (const bilibiliUrl of [
        'https://live.bilibili.com/1',
        'https://www.bilibili.com/video/BVsynthetic/',
    ]) {
        const bilibiliArguments = runWrapper([...commonArguments, bilibiliUrl]);
        assert.deepEqual([
            ...bilibiliArguments.slice(0, 3),
            '<COOKIE_PATH>',
            ...bilibiliArguments.slice(4),
        ], [
            '--dump-single-json',
            '--no-warnings',
            '--cookies',
            '<COOKIE_PATH>',
            '--',
            bilibiliUrl,
        ]);
        assert.equal(
            fs.statSync(bilibiliArguments[3]).ino,
            fs.statSync(bilibiliCookiePath).ino);
    }

    // B 站 cookie 文件不存在时必须原样透传。
    fs.rmSync(bilibiliCookiePath, { force: true });
    assert.deepEqual(
        runWrapper([...commonArguments, 'https://live.bilibili.com/1']),
        [...commonArguments, 'https://live.bilibili.com/1']);
    fs.writeFileSync(bilibiliCookiePath, 'synthetic-bilibili-cookie-file', 'utf8');

    // 旧版配置（无 bilibiliCookiePath 字段）保持透传，向后兼容。
    fs.writeFileSync(
        path.join(wrapperDirectory, 'config.json'),
        JSON.stringify({
            ytDlpPath: path.join(recorderDirectory, 'argv-recorder.exe'),
            youtubeCookiePath: cookiePath,
            javaScriptRuntime: `node:${nodePath}`,
        }),
        'utf8');
    assert.deepEqual(
        runWrapper([...commonArguments, 'https://live.bilibili.com/1']),
        [...commonArguments, 'https://live.bilibili.com/1']);

    for (const pageUrl of [
        'https://www.twitch.tv/synthetic_channel',
        'https://youtube.com.evil.example/watch?v=synthetic',
        'https://bilibili.com.evil.example/video/BVx/',
        'https://example.invalid/video',
    ]) {
        assert.deepEqual(
            runWrapper([...commonArguments, pageUrl]),
            [...commonArguments, pageUrl]);
    }
} finally {
    fs.rmSync(tempRoot, { recursive: true, force: true });
}

console.log('WebLab yt-dlp YouTube-only wrapper behavior passed');
