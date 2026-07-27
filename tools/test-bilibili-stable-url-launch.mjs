import fs from 'node:fs';
import vm from 'node:vm';
import { gunzipSync } from 'node:zlib';

const source = fs.readFileSync(
    new URL('../external-player.user.js', import.meta.url),
    'utf8');
const cases = [
    {
        name: 'live tracking query',
        pageUrl: 'https://live.bilibili.com/9576151?live_from=synthetic&spm_id_from=synthetic',
        expectedUrl: 'https://live.bilibili.com/9576151',
    },
    {
        name: 'live activity iframe room id',
        pageUrl: 'https://live.bilibili.com/activity/live-activity-battle/index.html?is_web_room_preload=1&room_id=9576151&uid=synthetic#synthetic',
        expectedUrl: 'https://live.bilibili.com/9576151',
    },
    {
        name: 'video part with tracking query',
        pageUrl: 'https://www.bilibili.com/video/BV1PdKp6dEGM/?spm_id_from=synthetic&p=2&from=synthetic#reply',
        expectedUrl: 'https://www.bilibili.com/video/BV1PdKp6dEGM/?p=2',
    },
];

async function exercise(pageUrl) {
    const opened = [];
    const logged = [];
    const context = {
        console: {
            log: (...values) => logged.push(values),
            error: (...values) => logged.push(values),
            warn: (...values) => logged.push(values),
        },
        navigator: { language: 'zh-CN', userLanguage: 'zh-CN' },
        location: { href: pageUrl, origin: new URL(pageUrl).origin },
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
    context.window.open = (value, target) => opened.push({ value, target });
    context.window.trustedTypes = {
        createPolicy: () => ({
            createHTML: value => value,
            createScript: value => value,
        }),
    };
    context.document = {
        title: 'Bilibili stable URL test',
        head: {},
        body: {},
        getElementsByTagName: () => [],
    };

    vm.createContext(context);
    vm.runInContext(`${source}
showLoading = () => undefined;
hideLoading = () => undefined;
showToast = () => undefined;

const testParser = new PARSER.YTDLP();
currentParser = testParser;
currentUrl = ${JSON.stringify(pageUrl)};
currentConfig = {
    global: {
        networkProxy: undefined,
        parser: { ytdlp: { preferredQuality: 'unlimited' } }
    }
};
translation = { loadFail: 'load failed' };
currentMedia.video = ${JSON.stringify(pageUrl)};
const player = defaultConfig.players.find(item => item.name === 'MPVNET');
globalThis.__stableUrlPromise = testParser.play(player);`, context, {
        timeout: 10_000,
    });

    await context.__stableUrlPromise;
    return { opened, logged };
}

for (const testCase of cases) {
    const result = await exercise(testCase.pageUrl);
    if (result.opened.length !== 1 ||
        result.opened[0].target !== '_self' ||
        !result.opened[0].value.startsWith('ush://MPVNET?')) {
        throw new Error(`${testCase.name}: expected one MPVNET launch`);
    }

    const payload = result.opened[0].value.slice(
        result.opened[0].value.indexOf('?') + 1);
    const decoded = gunzipSync(Buffer.from(payload, 'base64')).toString('utf8');
    if (decoded !== `"${testCase.expectedUrl}"`) {
        throw new Error(`${testCase.name}: unstable URL was passed to MPV`);
    }

    const logText = result.logged.flat().map(value => String(value)).join('\n');
    if (logText.includes(testCase.pageUrl) || logText.includes('synthetic')) {
        throw new Error(`${testCase.name}: tracking data was exposed in logs`);
    }
}

console.log('Bilibili stable URL launch behavior passed');
