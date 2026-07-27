import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import { serializeSiteCookies, serializeYoutubeCookies } from
    './weblab-youtube-cookie-extension/cookie-export.mjs';

const projectDirectory = fileURLToPath(new URL('../', import.meta.url));
const hostProject = path.join(
    projectDirectory,
    'tools',
    'youtube-cookie-native-host',
    'YoutubeCookieNativeHost.csproj');
const hostSourceDirectory = path.dirname(hostProject);
const tempRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'mpv-weblab-cookie-host-'));
const publishDirectory = path.join(tempRoot, 'host');
const outputPath = path.join(tempRoot, 'authorized', 'youtube-cookies.txt');
const bilibiliOutputPath = path.join(tempRoot, 'authorized', 'bilibili-cookies.txt');

function encodeNativeMessage(message) {
    const json = Buffer.from(JSON.stringify(message), 'utf8');
    const header = Buffer.alloc(4);
    header.writeUInt32LE(json.length, 0);
    return Buffer.concat([header, json]);
}

function decodeNativeResponse(buffer) {
    assert.ok(Buffer.isBuffer(buffer));
    assert.ok(buffer.length >= 4);
    const length = buffer.readUInt32LE(0);
    assert.equal(buffer.length, length + 4);
    return JSON.parse(buffer.subarray(4).toString('utf8'));
}

function runHost(cookiesText, extraFields = {}) {
    return spawnSync(
        path.join(publishDirectory, 'mpv-weblab-youtube-cookie-host.exe'),
        [],
        {
            cwd: publishDirectory,
            input: encodeNativeMessage({ version: 1, cookiesText, ...extraFields }),
            windowsHide: true,
            timeout: 10_000,
        });
}

try {
    const build = spawnSync('dotnet', [
        'publish', hostProject,
        '--configuration', 'Release',
        '--output', publishDirectory,
        '--no-self-contained',
    ], {
        cwd: projectDirectory,
        encoding: 'utf8',
        windowsHide: true,
        timeout: 120_000,
    });
    if (build.status !== 0) {
        throw new Error('WebLab YouTube cookie native host build failed');
    }
    fs.writeFileSync(
        path.join(publishDirectory, 'config.json'),
        JSON.stringify({ outputPath, bilibiliOutputPath }),
        'utf8');

    const validText = serializeYoutubeCookies([{
        domain: '.youtube.com',
        path: '/',
        secure: true,
        expirationDate: 4102444800,
        httpOnly: true,
        name: 'YT_SESSION',
        value: 'synthetic-session-value',
    }]);
    const validResult = runHost(validText);
    assert.equal(validResult.status, 0);
    assert.equal(String(validResult.stderr || ''), '');
    assert.deepEqual(decodeNativeResponse(validResult.stdout), { ok: true });
    assert.equal(fs.readFileSync(outputPath, 'utf8'), validText);

    const rejectedText = [
        '# Netscape HTTP Cookie File',
        '# Generated locally for MPV WebLab. Do not share.',
        '.twitch.tv\tTRUE\t/\tTRUE\t4102444800\tSESSION\tmust-be-rejected',
        '',
    ].join('\n');
    fs.rmSync(outputPath, { force: true });
    const rejectedResult = runHost(rejectedText);
    assert.notEqual(rejectedResult.status, 0);
    assert.equal(String(rejectedResult.stderr || ''), '');
    assert.deepEqual(decodeNativeResponse(rejectedResult.stdout), { ok: false });
    assert.equal(fs.existsSync(outputPath), false);

    // bilibili 消息（带 site 字段）写到独立文件，不碰 youtube 文件。
    const bilibiliText = serializeSiteCookies('bilibili', [{
        domain: '.bilibili.com',
        path: '/',
        secure: true,
        expirationDate: 4102444800,
        httpOnly: true,
        name: 'SESSDATA',
        value: 'synthetic-bilibili-session',
    }]);
    fs.rmSync(outputPath, { force: true });
    const bilibiliResult = runHost(bilibiliText, { site: 'bilibili' });
    assert.equal(bilibiliResult.status, 0);
    assert.equal(String(bilibiliResult.stderr || ''), '');
    assert.deepEqual(decodeNativeResponse(bilibiliResult.stdout), { ok: true });
    assert.equal(fs.readFileSync(bilibiliOutputPath, 'utf8'), bilibiliText);
    assert.equal(fs.existsSync(outputPath), false);

    // 站点与域名交叉必须拒绝：bilibili 消息里混入 youtube 域 cookie。
    fs.rmSync(bilibiliOutputPath, { force: true });
    const crossSiteResult = runHost(validText, { site: 'bilibili' });
    assert.notEqual(crossSiteResult.status, 0);
    assert.deepEqual(decodeNativeResponse(crossSiteResult.stdout), { ok: false });
    assert.equal(fs.existsSync(bilibiliOutputPath), false);

    // 未知站点必须拒绝。
    const unknownSiteResult = runHost(validText, { site: 'twitch' });
    assert.notEqual(unknownSiteResult.status, 0);
    assert.deepEqual(decodeNativeResponse(unknownSiteResult.stdout), { ok: false });

    const nativeHostManifest = JSON.parse(fs.readFileSync(
        path.join(hostSourceDirectory, 'native-host-manifest.json'),
        'utf8'));
    assert.deepEqual(nativeHostManifest, {
        name: 'mpv_weblab_youtube_cookie_sync',
        description: 'Writes a YouTube-only cookie file for MPV WebLab.',
        path: 'D:\\Apps\\MPV-WebLab\\youtube-cookie-native-host\\mpv-weblab-youtube-cookie-host.exe',
        type: 'stdio',
        allowed_origins: [
            'chrome-extension://mkfocliccanidollbpnmaedkbmadjdai/',
        ],
    });
    const deploymentConfig = JSON.parse(fs.readFileSync(
        path.join(hostSourceDirectory, 'deployment-config.json'),
        'utf8'));
    assert.deepEqual(deploymentConfig, {
        outputPath:
            'C:\\Users\\Administrator\\Downloads\\MPV-WebLab\\youtube-cookies.txt',
        bilibiliOutputPath:
            'C:\\Users\\Administrator\\Downloads\\MPV-WebLab\\bilibili-cookies.txt',
    });
} finally {
    fs.rmSync(tempRoot, { recursive: true, force: true });
}

console.log('WebLab YouTube cookie native host boundary passed');
