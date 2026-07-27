import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import vm from 'node:vm';
import { fileURLToPath } from 'node:url';
import { gunzipSync } from 'node:zlib';

const projectDirectory = fileURLToPath(new URL('../', import.meta.url));
const sourcePath = path.join(projectDirectory, 'external-player.user.js');
const builderPath = path.join(projectDirectory, 'tools', 'build-weblab-userscript.mjs');
const tempDirectory = fs.mkdtempSync(path.join(os.tmpdir(), 'mpv-weblab-userscript-'));
const outputPath = path.join(tempDirectory, 'external-player.weblab.user.js');

function sha256(filePath) {
    return createHash('sha256').update(fs.readFileSync(filePath)).digest('hex');
}

async function exercisePlayback(source, pageUrl) {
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
        title: 'WebLab userscript build test',
        head: {},
        body: {},
        getElementsByTagName: () => [],
    };

    vm.createContext(context);
    vm.runInContext(`${source}
showLoading = () => undefined;
hideLoading = () => undefined;
showToast = () => undefined;

currentUrl = ${JSON.stringify(pageUrl)};
initTop = () => undefined;
init(currentUrl);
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
const testParser = currentParser;
if (testParser) {
    currentParser = testParser;
    translation = { loadFail: 'load failed' };
    currentMedia.webpage = ${JSON.stringify(pageUrl)};
    currentMedia.cookie = 'synthetic-cookie-sentinel';

    const player = defaultConfig.players.find(item => item.name === 'MPVNET');
    globalThis.__weblabPlaybackPromise = testParser.play(player);
} else {
    globalThis.__weblabPlaybackPromise = Promise.resolve();
}`, context, { timeout: 10000 });

    await context.__weblabPlaybackPromise;
    return { opened, logged };
}

const sourceHashBefore = sha256(sourcePath);

try {
    const buildResult = spawnSync(process.execPath, [builderPath, '--output', outputPath], {
        cwd: projectDirectory,
        encoding: 'utf8',
        windowsHide: true,
    });
    if (buildResult.status !== 0 || !fs.existsSync(outputPath)) {
        throw new Error('WebLab userscript generator did not create an artifact');
    }

    if (sha256(sourcePath) !== sourceHashBefore) {
        throw new Error('WebLab userscript generator modified the source userscript');
    }

    const syntaxResult = spawnSync(process.execPath, ['--check', outputPath], {
        encoding: 'utf8',
        windowsHide: true,
    });
    if (syntaxResult.status !== 0) {
        throw new Error('generated WebLab userscript has invalid syntax');
    }

    const generatedSource = fs.readFileSync(outputPath, 'utf8');
    if (!generatedSource.includes('// @name                    External Player · WebLab Safe') ||
        !generatedSource.includes('// @name:zh-CN              外部播放器 · WebLab 安全版') ||
        !generatedSource.includes('// @namespace               external-player/weblab-safe-local') ||
        !generatedSource.includes('// @version                 1.4.3.6') ||
        !generatedSource.includes('// @noframes') ||
        !generatedSource.includes("const PROJECT_NAME = 'external-player-weblab-safe';") ||
        generatedSource.includes('@downloadURL') ||
        generatedSource.includes('@updateURL')) {
        throw new Error('generated WebLab userscript identity is not isolated');
    }

    const isolatedSchemeCount = generatedSource.match(/ush-weblab:\/\//g)?.length || 0;
    if (isolatedSchemeCount !== 5 || /ush:\/\//.test(generatedSource)) {
        throw new Error('generated WebLab userscript contains a non-isolated protocol path');
    }
    if (!generatedSource.includes('const WEBLAB_URL_ONLY_MODE = true;')) {
        throw new Error('generated WebLab userscript is not URL-only');
    }

    const safePageUrl =
        'https://www.youtube.com/watch?v=synthetic-safe-value';
    const safeResult = await exercisePlayback(generatedSource, safePageUrl);
    if (safeResult.opened.length !== 1 ||
        safeResult.opened[0].target !== '_self' ||
        !safeResult.opened[0].value.startsWith('ush-weblab://MPVNET?')) {
        throw new Error('generated WebLab userscript did not use the isolated protocol');
    }

    const payload = safeResult.opened[0].value.slice(
        safeResult.opened[0].value.indexOf('?') + 1);
    const decodedPayload = gunzipSync(Buffer.from(payload, 'base64')).toString('utf8');
    if (decodedPayload !== `"${safePageUrl}"`) {
        throw new Error('generated WebLab userscript did not preserve one page URL');
    }

    const livePageUrl =
        'https://live.bilibili.com/9576151?live_from=synthetic&spm_id_from=synthetic';
    const liveResult = await exercisePlayback(generatedSource, livePageUrl);
    if (liveResult.opened.length !== 1 ||
        !liveResult.opened[0].value.startsWith('ush-weblab://MPVNET?')) {
        throw new Error('generated WebLab live page did not use the isolated protocol');
    }
    const livePayload = liveResult.opened[0].value.slice(
        liveResult.opened[0].value.indexOf('?') + 1);
    const decodedLivePayload = gunzipSync(
        Buffer.from(livePayload, 'base64')).toString('utf8');
    if (decodedLivePayload !== '"https://live.bilibili.com/9576151"') {
        throw new Error('generated WebLab live page did not use a stable top-level URL');
    }

    const safeLogText = safeResult.logged.flat().map(value => String(value)).join('\n');
    if (safeLogText.includes(safePageUrl) ||
        safeLogText.includes('ush-weblab://') ||
        safeLogText.includes('synthetic-cookie-sentinel')) {
        throw new Error('generated WebLab userscript exposed private launch details');
    }

    const unsafePageUrl =
        'https://www.youtube.com/watch\n--script=synthetic-unsafe-value';
    const unsafeResult = await exercisePlayback(generatedSource, unsafePageUrl);
    if (unsafeResult.opened.length !== 0) {
        throw new Error('generated WebLab userscript launched an unsafe address');
    }
    const unsafeLogText = unsafeResult.logged.flat().map(value => String(value)).join('\n');
    if (unsafeLogText.includes(unsafePageUrl) ||
        unsafeLogText.includes('synthetic-unsafe-value')) {
        throw new Error('generated WebLab userscript logged an unsafe address');
    }
} finally {
    fs.rmSync(tempDirectory, { recursive: true, force: true });
}

console.log('WebLab userscript generator passed');
