import { spawn } from 'node:child_process';
import fs from 'node:fs';
import { gzipSync } from 'node:zlib';

const handlerPath =
    'D:\\Apps\\MPV-WebLab\\url-scheme-handler-lab\\url-scheme-handler-lab.exe';
const configPath =
    'D:\\Apps\\MPV-WebLab\\url-scheme-handler-lab\\config.json';
const expectedPlayerPath = 'D:\\Apps\\MPV-WebLab\\mpvnet.exe';
const args = process.argv.slice(2);
const validateOnly = args[0] === '--validate-only';
const pageUrl = validateOnly ? (args[1] || '') : (args[0] || '');

const stableBilibiliPage = /^(?:https:\/\/live\.bilibili\.com\/\d+|https:\/\/www\.bilibili\.com\/video\/BV[A-Za-z0-9]+\/(?:\?p=[1-9]\d*)?)$/;
if ((validateOnly && args.length !== 2) ||
    (!validateOnly && args.length !== 1) ||
    !stableBilibiliPage.test(pageUrl)) {
    throw new Error('Expected one stable public Bilibili video or live room URL');
}
if (validateOnly) {
    console.log('WebLab public page URL validation passed');
    process.exit(0);
}
if (!fs.existsSync(handlerPath) || !fs.existsSync(expectedPlayerPath)) {
    throw new Error('WebLab launch prerequisites are unavailable');
}

const config = JSON.parse(fs.readFileSync(configPath, 'utf8'));
if (!Array.isArray(config.apps) ||
    config.apps.length !== 1 ||
    config.apps[0]?.name !== 'MPVNET' ||
    config.apps[0]?.path !== expectedPlayerPath) {
    throw new Error('WebLab config is not isolated to the expected player');
}

const encodedPayload = gzipSync(Buffer.from(`"${pageUrl}"`, 'utf8'))
    .toString('base64');
const protocolUri =
    `ush-weblab://MPVNET?${encodeURIComponent(encodedPayload)}`;
const child = spawn(handlerPath, ['run', protocolUri], {
    detached: true,
    stdio: 'ignore',
    windowsHide: true,
});
await new Promise((resolve, reject) => {
    child.once('spawn', resolve);
    child.once('error', reject);
});
child.unref();

console.log('WebLab public page launch dispatched');
