import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import fs from 'node:fs';

import {
    serializeSiteCookies,
    serializeYoutubeCookies,
} from './weblab-youtube-cookie-extension/cookie-export.mjs';

const syntheticCookies = [
    {
        domain: '.youtube.com',
        path: '/',
        secure: true,
        expirationDate: 4102444800,
        httpOnly: true,
        name: 'YT_SESSION',
        value: 'synthetic-session-value',
    },
    {
        domain: 'www.youtube.com',
        path: '/watch',
        secure: false,
        session: true,
        httpOnly: false,
        name: 'YT_PREF',
        value: 'synthetic-preference-value',
    },
    {
        domain: '.google.com',
        path: '/',
        secure: true,
        httpOnly: true,
        name: 'GOOGLE_SESSION',
        value: 'must-not-be-exported',
    },
    {
        domain: '.twitch.tv',
        path: '/',
        secure: true,
        httpOnly: true,
        name: 'TWITCH_SESSION',
        value: 'must-not-be-exported',
    },
    {
        domain: '.youtube.com.evil.example',
        path: '/',
        secure: true,
        httpOnly: true,
        name: 'SPOOFED_SESSION',
        value: 'must-not-be-exported',
    },
    {
        domain: '.bilibili.com',
        path: '/',
        secure: true,
        expirationDate: 4102444800,
        httpOnly: true,
        name: 'SESSDATA',
        value: 'synthetic-bilibili-session',
    },
];

const serialized = serializeYoutubeCookies(syntheticCookies);
const expected = [
    '# Netscape HTTP Cookie File',
    '# Generated locally for MPV WebLab. Do not share.',
    '#HttpOnly_.youtube.com\tTRUE\t/\tTRUE\t4102444800\tYT_SESSION\tsynthetic-session-value',
    'www.youtube.com\tFALSE\t/watch\tFALSE\t0\tYT_PREF\tsynthetic-preference-value',
    '',
].join('\n');

assert.equal(serialized, expected);
assert.equal(serialized.includes('GOOGLE_SESSION'), false);
assert.equal(serialized.includes('TWITCH_SESSION'), false);
assert.equal(serialized.includes('SPOOFED_SESSION'), false);
assert.equal(serialized.includes('SESSDATA'), false);

const bilibiliExpected = [
    '# Netscape HTTP Cookie File',
    '# Generated locally for MPV WebLab. Do not share.',
    '#HttpOnly_.bilibili.com\tTRUE\t/\tTRUE\t4102444800\tSESSDATA\tsynthetic-bilibili-session',
    '',
].join('\n');
const bilibiliSerialized = serializeSiteCookies('bilibili', syntheticCookies);
assert.equal(bilibiliSerialized, bilibiliExpected);
assert.equal(bilibiliSerialized.includes('YT_SESSION'), false);
assert.throws(() => serializeSiteCookies('twitch', syntheticCookies));

const listeners = {};
const alarms = [];
const nativeMessages = [];
globalThis.chrome = {
    runtime: {
        onInstalled: {
            addListener(listener) {
                listeners.installed = listener;
            },
        },
        onStartup: {
            addListener(listener) {
                listeners.startup = listener;
            },
        },
        async sendNativeMessage(hostName, message) {
            nativeMessages.push({ hostName, message });
            return { ok: true };
        },
    },
    cookies: {
        async getAll(details) {
            assert.ok(['youtube.com', 'bilibili.com'].includes(details?.domain));
            return syntheticCookies;
        },
        onChanged: {
            addListener(listener) {
                listeners.cookieChanged = listener;
            },
        },
    },
    alarms: {
        create(name, details) {
            alarms.push({ name, details });
        },
        onAlarm: {
            addListener(listener) {
                listeners.alarm = listener;
            },
        },
    },
};

await import(
    `./weblab-youtube-cookie-extension/background.mjs?test=${Date.now()}`);

assert.equal(typeof listeners.installed, 'function');
assert.equal(typeof listeners.startup, 'function');
assert.equal(typeof listeners.cookieChanged, 'function');
assert.equal(typeof listeners.alarm, 'function');

listeners.cookieChanged({
    cookie: { domain: '.twitch.tv' },
    removed: false,
});
assert.equal(alarms.length, 0);

listeners.installed();
listeners.startup();
listeners.cookieChanged({
    cookie: { domain: '.youtube.com' },
    removed: false,
});
assert.equal(alarms.length, 5);
assert.equal(
    alarms.filter(item => item.name === 'export-youtube-cookies').length, 3);
assert.equal(
    alarms.filter(item => item.name === 'export-bilibili-cookies').length, 2);
assert.equal(alarms.every(item => Number.isFinite(item.details.when)), true);
listeners.cookieChanged({
    cookie: { domain: '.bilibili.com' },
    removed: false,
});
assert.equal(alarms.length, 6);

await listeners.alarm({ name: 'unrelated-alarm' });
assert.equal(nativeMessages.length, 0);
await listeners.alarm({ name: 'export-youtube-cookies' });
await listeners.alarm({ name: 'export-bilibili-cookies' });
assert.deepEqual(nativeMessages, [{
    hostName: 'mpv_weblab_youtube_cookie_sync',
    message: {
        version: 1,
        site: 'youtube',
        cookiesText: expected,
    },
}, {
    hostName: 'mpv_weblab_youtube_cookie_sync',
    message: {
        version: 1,
        site: 'bilibili',
        cookiesText: bilibiliExpected,
    },
}]);

delete globalThis.chrome;

const manifest = JSON.parse(fs.readFileSync(
    new URL('./weblab-youtube-cookie-extension/manifest.json', import.meta.url),
    'utf8'));
assert.equal(manifest.manifest_version, 3);
assert.deepEqual(
    [...manifest.permissions].sort(),
    ['alarms', 'cookies', 'nativeMessaging']);
assert.deepEqual(manifest.host_permissions, [
    '*://youtube.com/*',
    '*://*.youtube.com/*',
    '*://bilibili.com/*',
    '*://*.bilibili.com/*',
]);
assert.deepEqual(manifest.background, {
    service_worker: 'background.mjs',
    type: 'module',
});
assert.equal('action' in manifest, false);
assert.equal(JSON.stringify(manifest).includes('<all_urls>'), false);
const extensionKey = Buffer.from(manifest.key, 'base64');
const extensionDigest = createHash('sha256')
    .update(extensionKey)
    .digest()
    .subarray(0, 16);
const extensionId = [...extensionDigest]
    .map(byte => String.fromCharCode(
        97 + (byte >> 4),
        97 + (byte & 15)))
    .join('');
assert.equal(extensionId, 'mkfocliccanidollbpnmaedkbmadjdai');

console.log('WebLab YouTube cookie extension serialization passed');
