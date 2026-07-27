import fs from 'node:fs';
import vm from 'node:vm';

const source = fs.readFileSync(new URL('../external-player.user.js', import.meta.url), 'utf8');
const sentinels = {
    video: 'https://media.invalid/watch?value=synthetic-video-sentinel',
    audio: 'https://media.invalid/audio?value=synthetic-audio-sentinel',
    subtitle: 'https://media.invalid/subtitle?value=synthetic-subtitle-sentinel',
    origin: 'https://origin.invalid/synthetic-origin-sentinel',
    referer: 'https://referer.invalid/synthetic-referer-sentinel',
    cookie: 'synthetic-cookie-sentinel',
    proxy: 'http://proxy.invalid/synthetic-proxy-sentinel',
    title: 'synthetic-title-sentinel',
};
const opened = [];
const logged = [];

const context = {
    console: {
        log: (...values) => logged.push(values),
        error: (...values) => logged.push(values),
        warn: (...values) => logged.push(values),
    },
    navigator: { language: 'zh-CN', userLanguage: 'zh-CN' },
    location: { href: sentinels.video, origin: 'https://media.invalid' },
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
    title: 'Launch log redaction test',
    head: {},
    body: {},
    getElementsByTagName: () => [],
};

vm.createContext(context);
vm.runInContext(source, context, { timeout: 10000 });

const serializedSentinels = JSON.stringify(sentinels);
vm.runInContext(`
const launchLogSentinels = ${serializedSentinels};
const launchLogMedia = {
    video: launchLogSentinels.video,
    audio: launchLogSentinels.audio,
    webpage: launchLogSentinels.video,
    subtitle: launchLogSentinels.subtitle,
    title: launchLogSentinels.title,
    origin: launchLogSentinels.origin,
    referer: launchLogSentinels.referer,
    cookie: launchLogSentinels.cookie,
    time: 42,
    bilibili: {
        cid: 'synthetic-cid',
        roomId: 'synthetic-room',
        vodManifest: 'synthetic-manifest',
        playlist: [],
        subtitle: undefined
    },
    ytdlp: {
        quality: '1080',
        networkProxy: launchLogSentinels.proxy
    }
};
const launchLogConfig = {
    networkProxy: launchLogSentinels.proxy
};

for (const playerName of ['IINA', 'PotPlayer', 'MPV', 'MPVNET']) {
    const player = defaultConfig.players.find(item => item.name === playerName);
    const media = launchLogMedia;
    const config = launchLogConfig;
    eval(policy.createScript(player.playEvent));
}

globalThis.__runUnsafeEvalFallbacks = async () => {
    policy = {
        createScript: () => {
            throw new Error('unsafe-eval blocked by synthetic policy');
        }
    };
    currentConfig = JSON.parse(JSON.stringify(defaultConfig));
    currentConfig.global.networkProxy = launchLogSentinels.proxy;
    translation = {
        loadFail: 'load failed',
        loadTimeout: 'load timeout'
    };
    loadingDiv = { style: {} };
    toastDiv = { style: {} };

    for (const playerName of ['IINA', 'PotPlayer']) {
        const parser = new PARSER.YTDLP();
        currentParser = parser;
        currentUrl = launchLogSentinels.video;
        location.href = launchLogSentinels.video;
        Object.assign(currentMedia, launchLogMedia);
        currentMedia.ytdlp = { ...launchLogMedia.ytdlp };
        currentMedia.bilibili = { ...launchLogMedia.bilibili };

        const defaultPlayer = defaultConfig.players.find(item => item.name === playerName);
        const player = {
            ...defaultPlayer,
            presetEvent: {
                ...defaultPlayer.presetEvent,
                closeAuto: false,
                pauseAuto: false
            }
        };
        await parser.play(player);
    }
};
`, context, { timeout: 10000 });

await context.__runUnsafeEvalFallbacks();

if (opened.length !== 6 || opened.some(item => item.target !== '_self')) {
    throw new Error('default launch paths did not produce the expected requests');
}

const logText = logged.flat().map(value => String(value)).join('\n');
if (Object.values(sentinels).some(value => logText.includes(value)) || logText.includes('ush://')) {
    throw new Error('default launch paths exposed private launch arguments');
}

console.log('Default launch argument log redaction passed');
