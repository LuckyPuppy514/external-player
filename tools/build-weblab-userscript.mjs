import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const sourcePath = fileURLToPath(new URL('../external-player.user.js', import.meta.url));

function replaceExactlyOnce(source, pattern, replacement, label) {
    const matches = source.match(pattern) || [];
    if (matches.length !== 1) {
        throw new Error(`Unexpected ${label} count`);
    }
    return source.replace(pattern, replacement);
}

export function buildWebLabUserscript(source) {
    let generated = source;
    generated = replaceExactlyOnce(
        generated,
        /^\/\/ @name[ \t]+.*$/m,
        '// @name                    External Player · WebLab Safe',
        'userscript name');
    generated = replaceExactlyOnce(
        generated,
        /^\/\/ @name:zh-CN[ \t]+.*$/m,
        '// @name:zh-CN              外部播放器 · WebLab 安全版',
        'localized userscript name');
    generated = replaceExactlyOnce(
        generated,
        /^\/\/ @namespace[ \t]+.*$/m,
        '// @namespace               external-player/weblab-safe-local',
        'userscript namespace');
    generated = replaceExactlyOnce(
        generated,
        /^\/\/ @version[ \t]+.*$/m,
        '// @version                 1.4.3.6',
        'WebLab userscript version');
    generated = replaceExactlyOnce(
        generated,
        /^\/\/ @include[ \t]+\*:\/\/\*$/m,
        [
            '// @match                   *://bilibili.com/*',
            '// @match                   *://*.bilibili.com/*',
            '// @match                   *://youtube.com/*',
            '// @match                   *://*.youtube.com/*',
            '// @match                   *://youtu.be/*',
            '// @match                   *://twitch.tv/*',
            '// @match                   *://*.twitch.tv/*',
        ].join('\n'),
        'WebLab website metadata');
    generated = replaceExactlyOnce(
        generated,
        /^\/\/ @run-at[ \t]+document-start\r?$/m,
        '$&\n// @noframes',
        'WebLab noframes metadata');
    generated = replaceExactlyOnce(
        generated,
        /const PROJECT_NAME = 'external-player';\r?\nconst WEBLAB_URL_ONLY_MODE = false;\r?\nconst WEBLAB_SUPPRESS_LEGACY_UI = false;\r?\nconst WEBLAB_BUTTON_LABEL = '';\r?\nconst WEBLAB_BUTTON_TITLE = '';/,
        "const PROJECT_NAME = 'external-player-weblab-safe';\nconst WEBLAB_URL_ONLY_MODE = true;\nconst WEBLAB_SUPPRESS_LEGACY_UI = true;\nconst WEBLAB_BUTTON_LABEL = 'W';\nconst WEBLAB_BUTTON_TITLE = 'WebLab Safe 1.4.3.6';",
        'WebLab identity and mode');

    const updateMetadataPattern =
        /^\/\/ @(?:downloadURL|updateURL)[^\r\n]*(?:\r?\n|$)/gm;
    const updateMetadata = generated.match(updateMetadataPattern) || [];
    if (updateMetadata.length !== 2) {
        throw new Error('Unexpected remote update metadata count');
    }
    generated = generated.replace(updateMetadataPattern, '');

    const productionSchemeCount = generated.match(/ush:\/\//g)?.length || 0;
    if (productionSchemeCount !== 5) {
        throw new Error('Unexpected production protocol path count');
    }
    generated = generated.replaceAll('ush://', 'ush-weblab://');

    const isolatedSchemeCount = generated.match(/ush-weblab:\/\//g)?.length || 0;
    if (isolatedSchemeCount !== 5 || /ush:\/\//.test(generated) || generated === source) {
        throw new Error('WebLab userscript isolation failed');
    }

    return generated;
}

function runCli() {
    if (process.argv.length !== 4 || process.argv[2] !== '--output') {
        throw new Error('Usage: build-weblab-userscript.mjs --output <new-file>');
    }

    const outputPath = path.resolve(process.argv[3]);
    if (path.normalize(outputPath).toLowerCase() ===
        path.normalize(sourcePath).toLowerCase()) {
        throw new Error('Refusing to overwrite the source userscript');
    }
    if (fs.existsSync(outputPath)) {
        throw new Error('Refusing to overwrite an existing WebLab artifact');
    }

    const source = fs.readFileSync(sourcePath, 'utf8');
    const generated = buildWebLabUserscript(source);
    fs.mkdirSync(path.dirname(outputPath), { recursive: true });
    fs.writeFileSync(outputPath, generated, 'utf8');
    console.log('WebLab userscript artifact created');
}

const invokedPath = process.argv[1] ? path.resolve(process.argv[1]) : '';
if (invokedPath === fileURLToPath(import.meta.url)) {
    runCli();
}
