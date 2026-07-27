import fs from 'node:fs';
import { gzipSync } from 'node:zlib';
import { spawnSync } from 'node:child_process';
import { createWebLabRecorderFixture } from './weblab-recorder-fixture.mjs';

const pageUrl = 'https://example.invalid/weblab-shell-normalization';
const payload = gzipSync(Buffer.from(JSON.stringify(pageUrl), 'utf8'))
    .toString('base64');
const request = `ush-weblab://MPVNET/?${encodeURIComponent(payload)}`;
const fixture = createWebLabRecorderFixture(
    'mpv-weblab-shell-normalization-');

try {
    const result = spawnSync(fixture.handlerPath, ['run', request], {
        encoding: 'utf8',
        env: fixture.environment,
        timeout: 10000,
        windowsHide: true,
    });
    if (result.error || result.status !== 0 ||
        !fs.existsSync(fixture.recordPath)) {
        throw new Error('handler rejected the Windows-normalized WebLab authority');
    }

    const recordedArguments = JSON.parse(
        fs.readFileSync(fixture.recordPath, 'utf8'));
    if (!Array.isArray(recordedArguments) ||
        recordedArguments.length !== 1 ||
        recordedArguments[0] !== pageUrl) {
        throw new Error('normalized WebLab authority changed the URL-only payload');
    }
    const output = `${result.stdout || ''}\n${result.stderr || ''}`;
    if (output.includes(pageUrl) || output.includes(request)) {
        throw new Error('normalized WebLab handler output exposed request details');
    }
    fs.rmSync(fixture.recordPath, { force: true });

    const disallowedAuthorities = [
        `ush-weblab://MPVNET/extra?${encodeURIComponent(payload)}`,
        `ush-weblab://MPVNET//?${encodeURIComponent(payload)}`,
    ];
    for (const disallowedRequest of disallowedAuthorities) {
        const rejected = spawnSync(
            fixture.handlerPath,
            ['run', disallowedRequest],
            {
            encoding: 'utf8',
            env: fixture.environment,
            timeout: 10000,
            windowsHide: true,
        });
        if (rejected.error || rejected.status !== 1 ||
            fs.existsSync(fixture.recordPath)) {
            throw new Error('handler accepted a WebLab authority with a path');
        }
    }
} finally {
    fixture.cleanup();
}

console.log('WebLab handler Shell normalization passed');
