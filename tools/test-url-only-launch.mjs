import fs from 'node:fs';
import vm from 'node:vm';
import { gunzipSync } from 'node:zlib';

const source = fs.readFileSync(new URL('../external-player.user.js', import.meta.url), 'utf8');
const pageUrl = 'https://example.invalid/视频/%25?q=第一集%26第二集';
const opened = [];
const logged = [];
const errors = [];

const context = {
    console: {
        log: (...values) => logged.push(values),
        error: (...values) => errors.push(values),
        warn: () => undefined,
    },
    navigator: { language: 'zh-CN', userLanguage: 'zh-CN' },
    location: { href: pageUrl, origin: 'https://example.invalid' },
    localStorage: {},
    GM_getValue: () => undefined,
    GM_setValue: () => undefined,
    setInterval: () => 0,
    clearInterval: () => undefined,
    setTimeout: () => 0,
    clearTimeout: () => undefined,
    TextEncoder,
    URL,
    URLSearchParams,
    btoa: value => Buffer.from(value, 'binary').toString('base64'),
    atob: value => Buffer.from(value, 'base64').toString('binary'),
};

context.window = context;
context.self = context;
context.top = context;
context.parent = context;
context.window.top = context;
context.window.history = { length: 2 };
context.window.open = (value, target) => {
    opened.push({ value, target });
};
context.window.trustedTypes = {
    createPolicy: () => ({
        createHTML: value => value,
        createScript: value => value,
    }),
};
context.document = {
    title: 'URL-only launch test',
    head: {},
    body: {},
    getElementsByTagName: () => [],
};

vm.createContext(context);
vm.runInContext(`${source}
showLoading = () => undefined;
hideLoading = () => undefined;
showToast = message => {
    globalThis.__toast = String(message);
};

const testParser = new PARSER.YTDLP();
currentParser = testParser;
currentUrl = ${JSON.stringify(pageUrl)};
currentConfig = {
    global: {
        networkProxy: 'http://proxy.invalid:8080',
        parser: {
            ytdlp: {
                preferredQuality: '1080'
            }
        }
    }
};
translation = { loadFail: 'load failed' };

currentMedia.video = ${JSON.stringify(pageUrl)};
currentMedia.webpage = ${JSON.stringify(pageUrl)};
currentMedia.audio = 'https://media.invalid/audio';
currentMedia.subtitle = 'https://media.invalid/subtitle';
currentMedia.origin = 'https://origin.invalid';
currentMedia.referer = 'https://referer.invalid';
currentMedia.cookie = 'sensitive-cookie-sentinel';
currentMedia.title = 'Sensitive title sentinel';
currentMedia.time = 123;
currentMedia.ytdlp.quality = '1080';
currentMedia.ytdlp.networkProxy = 'http://secondary-proxy.invalid:8080';

const player = defaultConfig.players.find(item => item.name === 'MPVNET');
globalThis.__urlOnlyLaunchPromise = testParser.play(player);`, context, { timeout: 10000 });

await context.__urlOnlyLaunchPromise;

if (opened.length !== 1) {
    const reason = errors.flat().find(value => value instanceof Error)?.message;
    const detail = reason || context.__toast;
    throw new Error(`expected exactly one protocol launch request${detail ? ` (${detail})` : ''}`);
}
if (opened[0].target !== '_self' || !opened[0].value.startsWith('ush://MPVNET?')) {
    throw new Error('expected one MPVNET protocol launch request');
}

const payload = opened[0].value.slice(opened[0].value.indexOf('?') + 1);
const decoded = gunzipSync(Buffer.from(payload, 'base64')).toString('utf8');
if (decoded !== `"${pageUrl}"`) {
    throw new Error('protocol payload must contain only the original page URL');
}

const logText = logged.flat().map(value => String(value)).join('\n');
if (logText.includes(pageUrl) || logText.includes('sensitive-cookie-sentinel')) {
    throw new Error('console output must not expose the page URL or launch arguments');
}

console.log('URL-only launch behavior passed');
