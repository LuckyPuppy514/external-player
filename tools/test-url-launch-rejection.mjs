import fs from 'node:fs';
import vm from 'node:vm';

const source = fs.readFileSync(new URL('../external-player.user.js', import.meta.url), 'utf8');
const unsafeCases = [
    {
        name: 'non-http scheme',
        value: 'file:///C:/media/sample.mp4',
    },
    {
        name: 'control character',
        value: 'https://example.invalid/watch\n--profile=unsafe',
    },
    {
        name: 'quote escape',
        value: 'https://example.invalid/watch" --script=unsafe',
    },
    {
        name: 'option-shaped input',
        value: '--script=unsafe',
    },
];

async function exercisePlayback(pageUrl) {
    const opened = [];
    const logged = [];
    const context = {
        console: {
            log: (...values) => logged.push(values),
            error: (...values) => logged.push(values),
            warn: (...values) => logged.push(values),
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
        title: 'Unsafe URL rejection test',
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
        parser: {
            ytdlp: {
                preferredQuality: 'unlimited'
            }
        }
    }
};
translation = { loadFail: 'load failed' };
currentMedia.webpage = ${JSON.stringify(pageUrl)};

const player = defaultConfig.players.find(item => item.name === 'MPVNET');
globalThis.__unsafeUrlPromise = testParser.play(player);`, context, { timeout: 10000 });

    await context.__unsafeUrlPromise;
    return { opened, logged };
}

for (const unsafeCase of unsafeCases) {
    const result = await exercisePlayback(unsafeCase.value);
    if (result.opened.length !== 0) {
        throw new Error(`${unsafeCase.name}: unsafe address was launched`);
    }

    const logText = result.logged.flat().map(value => String(value)).join('\n');
    if (logText.includes(unsafeCase.value)) {
        throw new Error(`${unsafeCase.name}: unsafe address was exposed in logs`);
    }
}

console.log('Unsafe URL rejection behavior passed');
