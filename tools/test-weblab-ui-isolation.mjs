import fs from 'node:fs';
import vm from 'node:vm';

import { buildWebLabUserscript } from './build-weblab-userscript.mjs';

const generatedSource = buildWebLabUserscript(fs.readFileSync(
    new URL('../external-player.user.js', import.meta.url),
    'utf8'));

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

const context = {
    console: { log: () => undefined, error: () => undefined, warn: () => undefined },
    navigator: { language: 'zh-CN', userLanguage: 'zh-CN' },
    location: {
        href: 'https://live.bilibili.com/9576151',
        origin: 'https://live.bilibili.com',
    },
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
context.window.addEventListener = () => undefined;
context.window.trustedTypes = {
    createPolicy: () => ({
        createHTML: value => value,
        createScript: value => value,
    }),
};
context.document = {
    title: 'WebLab UI isolation test',
    head: createElement('head'),
    body: createElement('body'),
    createElement,
    getElementById: () => null,
    getElementsByTagName: () => [],
    addEventListener: () => undefined,
};

vm.createContext(context);
vm.runInContext(`${generatedSource}
currentConfig = {
    global: {
        buttonXCoord: '0',
        buttonYCoord: '0',
        buttonScale: '1.00',
        buttonVisibilityDuration: '-1'
    },
    players: [
        { enable: true, name: 'MPV', iconSize: 50 },
        { enable: true, name: 'MPVNET', iconSize: 50 },
        { enable: true, name: 'PotPlayer', iconSize: 50 },
        { enable: true, name: 'IINA', iconSize: 50 }
    ]
};
translation = { rightClickChooseQuality: 'quality' };
currentParser = { supportsQualitySelection: () => false };
buttonDiv = document.createElement('div');
appendCss();
appendPlayButton();
globalThis.__uiResult = {
    css: style.innerHTML,
    buttonCount: buttonDiv.children.length,
    buttonText: buttonDiv.children[0].textContent,
    buttonTitle: buttonDiv.children[0].title
};`, context, { timeout: 10_000 });

const { css, buttonCount, buttonText, buttonTitle } = context.__uiResult;
if (!/#external-player-button-div[\s\S]*#external-player-weblab-button-div[\s\S]*display:\s*none\s*!important/.test(css)) {
    throw new Error('WebLab Safe did not suppress legacy player controls');
}
if (buttonCount !== 1 || buttonText !== 'W' ||
    !String(buttonTitle).includes('WebLab Safe')) {
    throw new Error('WebLab Safe launch control is not uniquely identifiable');
}

console.log('WebLab UI isolation behavior passed');
