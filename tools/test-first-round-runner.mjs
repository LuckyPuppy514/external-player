import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const runnerPath = fileURLToPath(new URL('./test-first-round.mjs', import.meta.url));
const expectedChecks = [
    'userscript syntax',
    'URL-only behavior',
    'Bilibili stable URL behavior',
    'unsafe URL rejection',
    'navigation URL log redaction',
    'parser match log redaction',
    'launch argument log redaction',
    'parser error log redaction',
    'WebLab userscript generator',
    'WebLab site allowlist',
    'WebLab UI isolation',
    'WebLab ModernZ single window controls',
    'WebLab ModernZ subtitle button',
    'WebLab public website subtitle options',
    'WebLab handler windowless subsystem',
    'WebLab player normal window startup',
    'WebLab handler Shell normalization',
    'WebLab sanitized recorder smoke mode',
    'WebLab public page URL validation',
    'WebLab handler process',
    'WebLab YouTube credential extension',
    'WebLab YouTube credential native host',
    'WebLab YouTube extractor wrapper',
    'WebLab deployed player target',
    'WebLab handler rejection',
    'WebLab handler size limits',
    'WebLab handler path isolation',
    'Bilibili manifest regression',
    'MPV Lua script load and render checks',
    'path-isolation test syntax',
    'setting sync check',
];

const result = spawnSync(process.execPath, [runnerPath], {
    encoding: 'utf8',
    windowsHide: true,
});

if (result.status !== 0) {
    throw new Error('unified first-round regression command did not pass');
}

const output = String(result.stdout || '');
if (expectedChecks.some(check => !output.includes(`PASS ${check}`)) ||
    !output.includes('31/31 checks passed')) {
    throw new Error('unified first-round regression command omitted required checks');
}

if (/https?:\/\/|ush:\/\/|cookie|token/i.test(output)) {
    throw new Error('unified first-round regression output exposed request details');
}

console.log('Unified first-round regression command passed');
