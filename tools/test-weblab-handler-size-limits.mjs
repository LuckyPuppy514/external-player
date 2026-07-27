import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { gzipSync } from 'node:zlib';

const handlerExe = 'D:\\Apps\\MPV-WebLab\\url-scheme-handler-lab\\url-scheme-handler-lab.exe';
const maximumEncodedPayloadLength = 16 * 1024;
const maximumDecodedPayloadLength = 8 * 1024;

function buildRequest(decodedPayload) {
    const payload = gzipSync(Buffer.from(decodedPayload, 'utf8')).toString('base64');
    return `ush-weblab://MPVNET?${payload}`;
}

function buildDeterministicPath(length) {
    const alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';
    let state = 0x5a17c9e3;
    let result = '';

    for (let index = 0; index < length; index++) {
        state ^= state << 13;
        state ^= state >>> 17;
        state ^= state << 5;
        result += alphabet[(state >>> 0) % alphabet.length];
    }
    return result;
}

const encodedOversizeRequest = buildRequest(
    `"https://example.invalid/${buildDeterministicPath(18000)}"`);
const expandedOversizeRequest = buildRequest(
    `"https://example.invalid/${'a'.repeat(maximumDecodedPayloadLength)}"`);

const encodedPayloadLength = encodedOversizeRequest.slice(
    encodedOversizeRequest.indexOf('?') + 1).length;
if (encodedPayloadLength <= maximumEncodedPayloadLength ||
    encodedOversizeRequest.length >= 30000) {
    throw new Error('encoded-size test fixture is outside its required bounds');
}

const expandedPayloadLength =
    `"https://example.invalid/${'a'.repeat(maximumDecodedPayloadLength)}"`.length;
if (expandedPayloadLength <= maximumDecodedPayloadLength) {
    throw new Error('expanded-size test fixture is outside its required bounds');
}

const rejectedCases = [
    {
        name: 'encoded payload limit',
        request: encodedOversizeRequest,
    },
    {
        name: 'expanded payload limit',
        request: expandedOversizeRequest,
    },
];

if (!fs.existsSync(handlerExe)) {
    throw new Error('WebLab handler executable is unavailable');
}

for (const rejectedCase of rejectedCases) {
    const tempDirectory = fs.mkdtempSync(path.join(os.tmpdir(), 'mpv-weblab-size-'));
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
            throw new Error(`${rejectedCase.name}: oversized input launched a process`);
        }

        const output = `${result.stdout || ''}\n${result.stderr || ''}`;
        if (output.includes(rejectedCase.request)) {
            throw new Error(`${rejectedCase.name}: oversized input was exposed in output`);
        }
    } finally {
        fs.rmSync(tempDirectory, { recursive: true, force: true });
    }
}

console.log('WebLab handler size limits passed');
