import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { gzipSync } from 'node:zlib';

const deployedHandler =
    'D:\\Apps\\MPV-WebLab\\url-scheme-handler-lab\\url-scheme-handler-lab.exe';
const deployedRecorder =
    'D:\\Apps\\MPV-WebLab\\url-scheme-handler-lab\\argv-recorder.exe';
const pageUrl = 'https://example.invalid/path-boundary';
const payload = gzipSync(Buffer.from(`"${pageUrl}"`, 'utf8')).toString('base64');
const request = `ush-weblab://MPVNET?${payload}`;

if (!fs.existsSync(deployedHandler) || !fs.existsSync(deployedRecorder)) {
    throw new Error('WebLab handler test artifacts are unavailable');
}

const tempRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'mpv-weblab-path-'));
const simulatedWebLab = path.join(tempRoot, 'MPV-WebLab');
const handlerDirectory = path.join(simulatedWebLab, 'url-scheme-handler-lab');
const outsideDirectory = path.join(tempRoot, 'MPV-production-sentinel');
const handlerExe = path.join(handlerDirectory, 'url-scheme-handler-lab.exe');
const outsideExe = path.join(outsideDirectory, 'mpvnet.exe');
const recordPath = path.join(tempRoot, 'argv.json');

try {
    fs.mkdirSync(handlerDirectory, { recursive: true });
    fs.mkdirSync(outsideDirectory, { recursive: true });
    fs.copyFileSync(deployedHandler, handlerExe);
    fs.copyFileSync(deployedRecorder, outsideExe);
    fs.writeFileSync(
        path.join(handlerDirectory, 'config.json'),
        JSON.stringify({
            is_registry_added: false,
            apps: [{
                name: 'MPVNET',
                path: outsideExe,
            }],
        }),
        'utf8');

    const childEnvironment = {
        SystemRoot: process.env.SystemRoot,
        WINDIR: process.env.WINDIR,
        TEMP: tempRoot,
        TMP: tempRoot,
        MPV_WEBLAB_ARGV_RECORD_PATH: recordPath,
    };
    const result = spawnSync(handlerExe, ['run', request], {
        encoding: 'utf8',
        env: childEnvironment,
        timeout: 10000,
        windowsHide: true,
    });
    if (result.error) {
        throw new Error('path-isolation handler process could not run');
    }

    const observationDeadline = Date.now() + 300;
    while (!fs.existsSync(recordPath) && Date.now() < observationDeadline) {
        await new Promise(resolve => setTimeout(resolve, 25));
    }

    if (result.status === 0 || fs.existsSync(recordPath)) {
        await new Promise(resolve => setTimeout(resolve, 500));
        throw new Error('handler launched an executable outside the WebLab root');
    }

    const output = `${result.stdout || ''}\n${result.stderr || ''}`;
    if (output.includes(request) || output.includes(outsideExe)) {
        throw new Error('handler output exposed the rejected request or executable path');
    }
} finally {
    fs.rmSync(tempRoot, {
        recursive: true,
        force: true,
        maxRetries: 20,
        retryDelay: 50,
    });
}

console.log('WebLab handler executable path isolation passed');
