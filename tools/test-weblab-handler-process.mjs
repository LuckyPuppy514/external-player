import fs from 'node:fs';
import vm from 'node:vm';
import { spawnSync } from 'node:child_process';
import { gzipSync } from 'node:zlib';
import { buildWebLabUserscript } from './build-weblab-userscript.mjs';
import { createWebLabRecorderFixture } from './weblab-recorder-fixture.mjs';

const source = buildWebLabUserscript(
    fs.readFileSync(new URL('../external-player.user.js', import.meta.url), 'utf8'));
const pageUrl =
    'https://www.youtube.com/watch?v=synthetic-long-form%25&part=first%26second';
const opened = [];
const logged = [];

const context = {
    console: {
        log: (...values) => logged.push(values),
        error: (...values) => logged.push(values),
        warn: (...values) => logged.push(values),
    },
    navigator: { language: 'zh-CN', userLanguage: 'zh-CN' },
    location: { href: pageUrl, origin: 'https://www.youtube.com' },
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
    title: 'WebLab handler process test',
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
globalThis.__handlerProcessPromise = testParser.play(player);`, context, { timeout: 10000 });

await context.__handlerProcessPromise;

if (opened.length !== 1 || opened[0].target !== '_self') {
    throw new Error('userscript did not produce exactly one protocol request');
}
if (!opened[0].value.startsWith('ush-weblab://MPVNET?')) {
    throw new Error('userscript did not use the isolated WebLab protocol');
}
const fixture = createWebLabRecorderFixture('mpv-weblab-handler-', {
    handlerPath: process.env.MPV_WEBLAB_HANDLER_UNDER_TEST,
});

function buildRequest(url) {
    const payload = gzipSync(Buffer.from(JSON.stringify(url), 'utf8'))
        .toString('base64');
    return `ush-weblab://MPVNET?${encodeURIComponent(payload)}`;
}

function runHandler(request) {
    fs.rmSync(fixture.recordPath, { force: true });
    const result = spawnSync(fixture.handlerPath, ['run', request], {
        encoding: 'utf8',
        env: fixture.environment,
        timeout: 10000,
        windowsHide: true,
    });
    if (result.error || result.status !== 0) {
        throw new Error('WebLab handler process failed');
    }

    const deadline = Date.now() + 5000;
    while (!fs.existsSync(fixture.recordPath) && Date.now() < deadline) {
        const waitBuffer = new Int32Array(new SharedArrayBuffer(4));
        Atomics.wait(waitBuffer, 0, 0, 50);
    }
    if (!fs.existsSync(fixture.recordPath)) {
        throw new Error('argv recorder did not produce a result');
    }

    return {
        args: JSON.parse(fs.readFileSync(fixture.recordPath, 'utf8')),
        output: `${result.stdout || ''}\n${result.stderr || ''}`,
    };
}

try {
    const userscriptLaunch = runHandler(opened[0].value);
    const expectedProcessArgument = '--process-instance=multi';
    const expectedProxyArgument = `--http-proxy=${fixture.syntheticProxy}`;
    if (!Array.isArray(userscriptLaunch.args) ||
        userscriptLaunch.args.length !== 3 ||
        userscriptLaunch.args[0] !== expectedProcessArgument ||
        userscriptLaunch.args[1] !== expectedProxyArgument ||
        userscriptLaunch.args[2] !== `ytdl://${pageUrl}`) {
        throw new Error('YouTube launch did not use isolated proxy and ytdl policy');
    }
    if (userscriptLaunch.output.includes(pageUrl) ||
        userscriptLaunch.output.includes(opened[0].value) ||
        userscriptLaunch.output.includes(fixture.syntheticProxy)) {
        throw new Error('handler output exposed the page URL or protocol payload');
    }

    for (const youtubeUrl of [
        'https://youtu.be/synthetic-short',
        'https://m.youtube.com/watch?v=synthetic-mobile',
    ]) {
        const launch = runHandler(buildRequest(youtubeUrl));
        if (launch.args.length !== 3 ||
            launch.args[0] !== expectedProcessArgument ||
            launch.args[1] !== expectedProxyArgument ||
            launch.args[2] !== `ytdl://${youtubeUrl}`) {
            throw new Error('YouTube host variant missed isolated launch policy');
        }
    }

    for (const externalUrl of [
        'https://live.bilibili.com/1',
        'https://www.twitch.tv/synthetic_channel',
        'https://youtube.com.evil.example/watch?v=synthetic',
        'https://example.invalid/video',
    ]) {
        const launch = runHandler(buildRequest(externalUrl));
        if (launch.args.length !== 1 || launch.args[0] !== externalUrl) {
            throw new Error('non-YouTube launch inherited YouTube proxy policy');
        }
    }
} finally {
    fixture.cleanup();
}

// 显式 youtubeProxy 配置必须优先于环境/系统代理探测。
const configuredFixture = createWebLabRecorderFixture('mpv-weblab-handler-cfg-', {
    handlerPath: process.env.MPV_WEBLAB_HANDLER_UNDER_TEST,
    youtubeProxy: 'http://127.0.0.1:28080',
});
try {
    const youtubeUrl = 'https://www.youtube.com/watch?v=synthetic-configured';
    const payload = gzipSync(Buffer.from(JSON.stringify(youtubeUrl), 'utf8'))
        .toString('base64');
    fs.rmSync(configuredFixture.recordPath, { force: true });
    const result = spawnSync(
        configuredFixture.handlerPath,
        ['run', `ush-weblab://MPVNET?${encodeURIComponent(payload)}`],
        {
            encoding: 'utf8',
            env: configuredFixture.environment,
            timeout: 10000,
            windowsHide: true,
        });
    if (result.error || result.status !== 0) {
        throw new Error('configured-proxy handler process failed');
    }
    const deadline = Date.now() + 5000;
    while (!fs.existsSync(configuredFixture.recordPath) && Date.now() < deadline) {
        const waitBuffer = new Int32Array(new SharedArrayBuffer(4));
        Atomics.wait(waitBuffer, 0, 0, 50);
    }
    const configuredArgs =
        JSON.parse(fs.readFileSync(configuredFixture.recordPath, 'utf8'));
    if (configuredArgs.length !== 3 ||
        configuredArgs[0] !== '--process-instance=multi' ||
        configuredArgs[1] !== '--http-proxy=http://127.0.0.1:28080' ||
        configuredArgs[2] !== `ytdl://${youtubeUrl}`) {
        throw new Error('configured youtubeProxy did not override environment proxy');
    }
} finally {
    configuredFixture.cleanup();
}

// 非法 youtubeProxy 必须显式拒绝，而不是静默裸连。
const invalidFixture = createWebLabRecorderFixture('mpv-weblab-handler-bad-', {
    handlerPath: process.env.MPV_WEBLAB_HANDLER_UNDER_TEST,
    youtubeProxy: 'ftp://127.0.0.1:2121',
});
try {
    const youtubeUrl = 'https://www.youtube.com/watch?v=synthetic-invalid';
    const payload = gzipSync(Buffer.from(JSON.stringify(youtubeUrl), 'utf8'))
        .toString('base64');
    const rejected = spawnSync(
        invalidFixture.handlerPath,
        ['run', `ush-weblab://MPVNET?${encodeURIComponent(payload)}`],
        {
            encoding: 'utf8',
            env: invalidFixture.environment,
            timeout: 10000,
            windowsHide: true,
        });
    if (rejected.status !== 1) {
        throw new Error('invalid youtubeProxy was not rejected');
    }
    // 非 YouTube 地址不评估 youtubeProxy，必须照常放行。
    const bilibiliUrl = 'https://live.bilibili.com/1';
    const bilibiliPayload = gzipSync(Buffer.from(JSON.stringify(bilibiliUrl), 'utf8'))
        .toString('base64');
    fs.rmSync(invalidFixture.recordPath, { force: true });
    const accepted = spawnSync(
        invalidFixture.handlerPath,
        ['run', `ush-weblab://MPVNET?${encodeURIComponent(bilibiliPayload)}`],
        {
            encoding: 'utf8',
            env: invalidFixture.environment,
            timeout: 10000,
            windowsHide: true,
        });
    if (accepted.error || accepted.status !== 0) {
        throw new Error('invalid youtubeProxy leaked into non-YouTube launch');
    }
} finally {
    invalidFixture.cleanup();
}

console.log('WebLab handler process boundary passed');
