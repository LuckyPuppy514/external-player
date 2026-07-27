import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { gzipSync } from 'node:zlib';

const handlerExe = 'D:\\Apps\\MPV-WebLab\\url-scheme-handler-lab\\url-scheme-handler-lab.exe';

function buildRequest(appName, decodedPayload, scheme = 'ush-weblab') {
    const payload = gzipSync(Buffer.from(decodedPayload, 'utf8')).toString('base64');
    return `${scheme}://${appName}?${payload}`;
}

const rejectedCases = [
    {
        name: 'production protocol isolation',
        request: buildRequest(
            'MPVNET',
            '"https://example.invalid/video"',
            'ush'),
    },
    {
        name: 'malformed base64',
        request: 'ush-weblab://MPVNET?not-base64!',
    },
    {
        name: 'damaged gzip',
        request: `ush-weblab://MPVNET?${Buffer.from('not-gzip', 'utf8').toString('base64')}`,
    },
    {
        name: 'unknown application',
        request: buildRequest('UNKNOWN', '"https://example.invalid/video"'),
    },
    {
        name: 'multiple arguments',
        request: buildRequest(
            'MPVNET',
            '"https://example.invalid/video" "--script=unsafe"'),
    },
    {
        name: 'unsafe decoded scheme',
        request: buildRequest('MPVNET', '"file:///C:/media/sample.mp4"'),
    },
];

if (!fs.existsSync(handlerExe)) {
    throw new Error('WebLab handler executable is unavailable');
}

for (const rejectedCase of rejectedCases) {
    const tempDirectory = fs.mkdtempSync(path.join(os.tmpdir(), 'mpv-weblab-reject-'));
    const recordPath = path.join(tempDirectory, 'argv.json');

    try {
        const childEnvironment = {
            SystemRoot: process.env.SystemRoot,
            WINDIR: process.env.WINDIR,
            TEMP: tempDirectory,
            TMP: tempDirectory,
            MPV_WEBLAB_ARGV_RECORD_PATH: recordPath,
        };
        const result = spawnSync(handlerExe, ['run', rejectedCase.request], {
            encoding: 'utf8',
            env: childEnvironment,
            timeout: 10000,
            windowsHide: true,
        });
        if (result.error) {
            throw new Error(`${rejectedCase.name}: handler process could not run`);
        }

        const observationDeadline = Date.now() + 300;
        while (!fs.existsSync(recordPath) && Date.now() < observationDeadline) {
            await new Promise(resolve => setTimeout(resolve, 25));
        }

        if (result.status === 0 || fs.existsSync(recordPath)) {
            throw new Error(`${rejectedCase.name}: rejected input launched a process`);
        }

        const output = `${result.stdout || ''}\n${result.stderr || ''}`;
        if (output.includes(rejectedCase.request)) {
            throw new Error(`${rejectedCase.name}: rejected input was exposed in output`);
        }
    } finally {
        fs.rmSync(tempDirectory, { recursive: true, force: true });
    }
}

console.log('WebLab handler rejection behavior passed');
