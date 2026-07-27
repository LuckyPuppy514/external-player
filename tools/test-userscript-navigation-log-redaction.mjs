import fs from 'node:fs';
import vm from 'node:vm';

const source = fs.readFileSync(new URL('../external-player.user.js', import.meta.url), 'utf8');
const previousUrl = 'https://example.invalid/watch?episode=1';
const updatedUrl = `${previousUrl}&progress=2`;
const intervalCallbacks = [];
const logged = [];

const context = {
    console: {
        log: (...values) => logged.push(values),
        error: (...values) => logged.push(values),
        warn: (...values) => logged.push(values),
    },
    navigator: { language: 'zh-CN', userLanguage: 'zh-CN' },
    location: { href: previousUrl, origin: 'https://example.invalid' },
    localStorage: {},
    GM_getValue: () => undefined,
    GM_setValue: () => undefined,
    setInterval: callback => {
        intervalCallbacks.push(callback);
        return intervalCallbacks.length;
    },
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
context.window.open = () => undefined;
context.window.trustedTypes = {
    createPolicy: () => ({
        createHTML: value => value,
        createScript: value => value,
    }),
};
context.document = {
    title: 'Navigation log redaction test',
    head: {},
    body: {},
    getElementsByTagName: () => [],
};

vm.createContext(context);
vm.runInContext(source, context, { timeout: 10000 });

const navigationObserver = intervalCallbacks.at(-1);
if (typeof navigationObserver !== 'function') {
    throw new Error('navigation observer was not registered');
}

vm.runInContext(`currentUrl = ${JSON.stringify(previousUrl)};`, context);
context.location.href = updatedUrl;
navigationObserver();

const observedUrl = vm.runInContext('currentUrl', context);
if (observedUrl !== updatedUrl) {
    throw new Error('navigation observer did not update the current address');
}

const logText = logged.flat().map(value => String(value)).join('\n');
if (logText.includes(previousUrl) || logText.includes(updatedUrl) || logText.includes('ush://')) {
    throw new Error('navigation observer exposed a full page URL or protocol payload');
}

console.log('Navigation URL log redaction passed');
