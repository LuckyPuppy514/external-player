import { readFileSync, writeFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';

const toolDirectory = dirname(fileURLToPath(import.meta.url));
const projectDirectory = dirname(toolDirectory);
const settingPath = join(projectDirectory, 'setting.html');
const userscriptPath = join(projectDirectory, 'external-player.user.js');

const source = readFileSync(userscriptPath, 'utf8');
const eol = source.includes('\r\n') ? '\r\n' : '\n';
const settingHtml = readFileSync(settingPath, 'utf8')
    .replace(/\r\n/g, '\n')
    .replace(/\n$/, '')
    .replace(/\\/g, '\\\\')
    .replace(/`/g, '\\`')
    .replace(/\$\{/g, '\\${');
const indentedHtml = settingHtml
    .split('\n')
    .map(line => line ? `    ${line}` : '')
    .join(eol);

const embeddedSettingPattern = /    let settingIframeHtml = `\r?\n[\s\S]*?\r?\n    `;\r?\n    if \(SETTING_URL\) \{/;
if (!embeddedSettingPattern.test(source)) {
    throw new Error('Could not find the embedded setting.html block.');
}

const embeddedSetting = [
    '    let settingIframeHtml = `',
    indentedHtml,
    '    `;',
    '    if (SETTING_URL) {'
].join(eol);
const synchronizedSource = source.replace(embeddedSettingPattern, embeddedSetting);

if (process.argv.includes('--check')) {
    if (synchronizedSource !== source) {
        console.error('setting.html is not synchronized with external-player.user.js');
        process.exitCode = 1;
    } else {
        console.log('setting.html is synchronized');
    }
} else {
    writeFileSync(userscriptPath, synchronizedSource, 'utf8');
    console.log('Synchronized setting.html into external-player.user.js');
}
