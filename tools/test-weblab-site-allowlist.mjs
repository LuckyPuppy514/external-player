import fs from 'node:fs';
import vm from 'node:vm';

import { buildWebLabUserscript } from './build-weblab-userscript.mjs';

const generatedSource = buildWebLabUserscript(fs.readFileSync(
    new URL('../external-player.user.js', import.meta.url),
    'utf8'));
const metadata = generatedSource.slice(
    0,
    generatedSource.indexOf('// ==/UserScript=='));

const expectedMatches = [
    '*://bilibili.com/*',
    '*://*.bilibili.com/*',
    '*://youtube.com/*',
    '*://*.youtube.com/*',
    '*://youtu.be/*',
    '*://twitch.tv/*',
    '*://*.twitch.tv/*',
];
const actualMatches = [...metadata.matchAll(/^\/\/ @match\s+(.+)$/gm)]
    .map(match => match[1].trim());

if (metadata.includes('// @include                 *://*') ||
    JSON.stringify(actualMatches) !== JSON.stringify(expectedMatches)) {
    throw new Error('WebLab userscript metadata is not limited to approved websites');
}

function createElement(tagName) {
    return {
        tagName: tagName.toUpperCase(),
        style: {},
        children: [],
        addEventListener: () => undefined,
        appendChild(child) {
            this.children.push(child);
            return child;
        },
    };
}

function countLaunchButtons(pageUrl) {
    const parsedPageUrl = new URL(pageUrl);
    const context = {
        console: { log: () => undefined, error: () => undefined, warn: () => undefined },
        navigator: { language: 'zh-CN', userLanguage: 'zh-CN' },
        location: { href: pageUrl, origin: parsedPageUrl.origin },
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
    context.window.trustedTypes = {
        createPolicy: () => ({
            createHTML: value => value,
            createScript: value => value,
        }),
    };
    context.document = {
        title: 'WebLab site allowlist test',
        head: createElement('head'),
        body: createElement('body'),
        createElement,
        getElementsByTagName: () => [],
    };

    vm.createContext(context);
    vm.runInContext(`${generatedSource}
currentConfig = {
    global: {
        buttonScale: '1.00',
        buttonVisibilityDuration: '-1'
    },
    players: [{ enable: true, name: 'MPVNET', iconSize: 50 }]
};
translation = { rightClickChooseQuality: 'quality' };
currentParser = { supportsQualitySelection: () => false };
buttonDiv = document.createElement('div');
appendPlayButton();
globalThis.__launchButtonCount = buttonDiv.children.length;`, context, {
        timeout: 10_000,
    });

    return context.__launchButtonCount;
}

const allowedPages = [
    'https://bilibili.com/video/BV1Allowed?p=2',
    'https://www.bilibili.com/bangumi/play/ep123',
    'https://www.bilibili.com/bangumi/play/ss123',
    'https://live.bilibili.com/1',
    'https://live.bilibili.com/blanc/1',
    'https://youtube.com/watch?v=allowed',
    'https://m.youtube.com/watch?v=allowed',
    'https://www.youtube.com/shorts/allowed',
    'https://www.youtube.com/live/allowed',
    'https://youtu.be/allowed',
    'https://twitch.tv/synthetic_channel',
    'https://twitch.tv/videos/1',
    'https://www.twitch.tv/synthetic_channel/clip/AllowedClip',
    'https://clips.twitch.tv/AllowedClip',
];
const rejectedPages = [
    'https://example.invalid/video',
    'https://bilibili.com.evil.example/video',
    'https://youtube.com.evil.example/watch',
    'https://twitch.tv.evil.example/videos/1',
    'https://notyoutu.be/video',
    'https://www.bilibili.com/',
    'https://www.bilibili.com/?spm_id_from=synthetic',
    'https://t.bilibili.com/123',
    'https://space.bilibili.com/123/dynamic',
    'https://www.bilibili.com/v/popular/all',
    'https://www.youtube.com/',
    'https://www.youtube.com/feed/subscriptions',
    'https://www.youtube.com/results?search_query=synthetic',
    'https://www.youtube.com/watch',
    'https://youtu.be/',
    'https://www.twitch.tv/',
    'https://www.twitch.tv/directory',
    'https://www.twitch.tv/settings/profile',
];

if (allowedPages.some(pageUrl => countLaunchButtons(pageUrl) !== 1)) {
    throw new Error('WebLab launch control is missing on an approved website');
}
if (rejectedPages.some(pageUrl => countLaunchButtons(pageUrl) !== 0)) {
    throw new Error('WebLab launch control appeared outside approved websites');
}

function exerciseProtocolLaunch(pageUrl) {
    const opened = [];
    const context = {
        console: { log: () => undefined, error: () => undefined, warn: () => undefined },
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
        title: 'WebLab site allowlist launch test',
        head: {},
        body: {},
        getElementsByTagName: () => [],
    };

    vm.createContext(context);
    vm.runInContext(`${generatedSource}
try {
    launchMpvPlayer({ name: 'MPVNET' }, { webpage: ${JSON.stringify(pageUrl)} });
} catch (error) {
    globalThis.__launchError = String(error && error.message || error);
}`, context, { timeout: 10_000 });

    return { opened, error: context.__launchError };
}

for (const pageUrl of allowedPages) {
    const result = exerciseProtocolLaunch(pageUrl);
    if (result.opened.length !== 1 ||
        result.opened[0].target !== '_self' ||
        !result.opened[0].value.startsWith('ush-weblab://MPVNET?')) {
        throw new Error('WebLab protocol launch was blocked on an approved website');
    }
}
for (const pageUrl of rejectedPages) {
    const result = exerciseProtocolLaunch(pageUrl);
    if (result.opened.length !== 0 || !result.error || result.error.includes(pageUrl)) {
        throw new Error('WebLab protocol launch escaped the approved website boundary');
    }
}

function exerciseInitialization(pageUrl, existingButtonDisplay) {
    const context = {
        console: { log: () => undefined, error: () => undefined, warn: () => undefined },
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
    context.window.trustedTypes = {
        createPolicy: () => ({
            createHTML: value => value,
            createScript: value => value,
        }),
    };
    context.document = {
        title: 'WebLab site allowlist initialization test',
        head: {},
        body: {},
        getElementsByTagName: () => [],
    };

    vm.createContext(context);
    vm.runInContext(`${generatedSource}
globalThis.__initTopCalls = 0;
initTop = () => { globalThis.__initTopCalls++; };
if (${JSON.stringify(existingButtonDisplay)} !== undefined) {
    buttonDiv = { style: { display: ${JSON.stringify(existingButtonDisplay)} } };
    currentUrl = 'https://www.youtube.com/watch?v=synthetic-previous-video';
}
init(${JSON.stringify(pageUrl)});
globalThis.__initResult = {
    parserCreated: Boolean(currentParser),
    initTopCalls: globalThis.__initTopCalls,
    buttonDisplay: buttonDiv && buttonDiv.style.display
};`, context, { timeout: 10_000 });

    return context.__initResult;
}

for (const pageUrl of allowedPages) {
    const result = exerciseInitialization(pageUrl);
    if (!result.parserCreated || result.initTopCalls !== 1) {
        throw new Error('WebLab initialization was blocked on an approved website');
    }
}
for (const pageUrl of rejectedPages) {
    const result = exerciseInitialization(pageUrl);
    if (result.parserCreated || result.initTopCalls !== 0) {
        throw new Error('WebLab initialized outside approved websites');
    }
}

for (const pageUrl of [
    'https://www.bilibili.com/',
    'https://www.youtube.com/',
]) {
    const result = exerciseInitialization(pageUrl, 'flex');
    if (result.buttonDisplay !== 'none') {
        throw new Error('WebLab launch control remained visible after leaving a playable page');
    }
}

console.log('WebLab site allowlist behavior passed');
