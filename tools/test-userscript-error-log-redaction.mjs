import fs from 'node:fs';
import vm from 'node:vm';

const source = fs.readFileSync(new URL('../external-player.user.js', import.meta.url), 'utf8');
const sentinels = {
    time: 'https://private.invalid/time?value=synthetic-time-error',
    pause: 'https://private.invalid/pause?value=synthetic-pause-error',
    close: 'https://private.invalid/close?value=synthetic-close-error',
    retry: 'https://private.invalid/retry?value=synthetic-retry-error',
    videoInfo: 'https://private.invalid/video-info?value=synthetic-video-info-error',
};
const logged = [];

const context = {
    console: {
        log: (...values) => logged.push(values),
        error: (...values) => logged.push(values),
        warn: (...values) => logged.push(values),
    },
    navigator: { language: 'zh-CN', userLanguage: 'zh-CN' },
    location: { href: 'https://example.invalid/watch', origin: 'https://example.invalid' },
    localStorage: {},
    GM_getValue: () => undefined,
    GM_setValue: () => undefined,
    setInterval: () => 0,
    clearInterval: () => undefined,
    setTimeout: callback => {
        callback();
        return 1;
    },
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
context.window.open = () => undefined;
context.window.close = () => undefined;
context.window.trustedTypes = {
    createPolicy: () => ({
        createHTML: value => value,
        createScript: value => value,
    }),
};
context.document = {
    title: 'Error log redaction test',
    head: {},
    body: {},
    getElementsByTagName: () => [],
};

vm.createContext(context);
vm.runInContext(source, context, { timeout: 10000 });

vm.runInContext(`
const errorLogSentinels = ${JSON.stringify(sentinels)};

globalThis.__runSensitiveErrorPaths = async () => {
    let parser = new PARSER.YTDLP();

    document.getElementsByTagName = () => {
        throw new Error(errorLogSentinels.time);
    };
    await parser.parseTime();

    document.getElementsByTagName = () => {
        throw new Error(errorLogSentinels.pause);
    };
    await parser.pause();

    const originalTop = window.top;
    window.top = {
        get history() {
            throw new Error(errorLogSentinels.close);
        }
    };
    await parser.close();
    window.top = originalTop;

    Object.defineProperty(globalThis, '__INITIAL_STATE__', {
        configurable: true,
        get() {
            throw new Error(errorLogSentinels.videoInfo);
        }
    });
    const bilibiliParser = new PARSER.BILIBILI();
    await bilibiliParser.getVideoInfo();
    delete globalThis.__INITIAL_STATE__;

    parser = new PARSER.YTDLP();
    currentParser = parser;
    currentUrl = 'https://ddys.invalid/watch';
    location.href = currentUrl;
    currentConfig = JSON.parse(JSON.stringify(defaultConfig));
    translation = {
        loadFail: 'load failed',
        loadTimeout: 'load timeout'
    };
    loadingDiv = { style: {} };
    toastDiv = { style: {} };
    document.getElementsByClassName = () => {
        throw new Error(errorLogSentinels.retry);
    };

    const defaultPlayer = defaultConfig.players.find(item => item.name === 'IINA');
    const player = {
        ...defaultPlayer,
        presetEvent: {
            ...defaultPlayer.presetEvent,
            closeAuto: false,
            pauseAuto: false
        }
    };
    await parser.play(player);
};
`, context, { timeout: 10000 });

await context.__runSensitiveErrorPaths();

const logText = logged.flat().map(value => String(value)).join('\n');
if (Object.values(sentinels).some(value => logText.includes(value)) || logText.includes('ush://')) {
    throw new Error('parser error logging exposed private exception details');
}

const requiredMessages = [
    '获取开始时间失败',
    '暂停失败',
    '关闭失败',
    '第1次尝试解析失败',
    '第5次尝试解析失败',
    '读取页面视频信息失败',
];
if (requiredMessages.some(message => !logText.includes(message))) {
    throw new Error('parser error logging lost its diagnostic stage labels');
}

console.log('Parser error log redaction passed');
