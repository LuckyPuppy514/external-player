import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const deployedHandler =
    'D:\\Apps\\MPV-WebLab\\url-scheme-handler-lab\\url-scheme-handler-lab.exe';
const deployedRecorder =
    'D:\\Apps\\MPV-WebLab\\url-scheme-handler-lab\\argv-recorder.exe';

export function createWebLabRecorderFixture(prefix, options = {}) {
    const handlerSource = options.handlerPath || deployedHandler;
    const syntheticProxy = 'http://127.0.0.1:18080';
    if (!fs.existsSync(handlerSource) || !fs.existsSync(deployedRecorder)) {
        throw new Error('WebLab handler test artifacts are unavailable');
    }

    const tempRoot = fs.mkdtempSync(path.join(os.tmpdir(), prefix));
    const simulatedWebLab = path.join(tempRoot, 'MPV-WebLab');
    const handlerDirectory = path.join(
        simulatedWebLab,
        'url-scheme-handler-lab');
    const handlerPath = path.join(
        handlerDirectory,
        'url-scheme-handler-lab.exe');
    const recorderPath = path.join(handlerDirectory, 'argv-recorder.exe');
    const recordPath = path.join(tempRoot, 'argv.json');

    fs.mkdirSync(handlerDirectory, { recursive: true });
    fs.copyFileSync(handlerSource, handlerPath);
    fs.copyFileSync(deployedRecorder, recorderPath);
    const handlerConfig = {
        is_registry_added: false,
        apps: [{
            name: 'MPVNET',
            path: recorderPath,
        }],
    };
    if (options.youtubeProxy !== undefined) {
        handlerConfig.youtubeProxy = options.youtubeProxy;
    }
    fs.writeFileSync(
        path.join(handlerDirectory, 'config.json'),
        JSON.stringify(handlerConfig),
        'utf8');

    return {
        tempRoot,
        handlerPath,
        recordPath,
        syntheticProxy,
        environment: {
            SystemRoot: process.env.SystemRoot,
            WINDIR: process.env.WINDIR,
            TEMP: tempRoot,
            TMP: tempRoot,
            HTTP_PROXY: syntheticProxy,
            HTTPS_PROXY: syntheticProxy,
            MPV_WEBLAB_ARGV_RECORD_PATH: recordPath,
        },
        cleanup() {
            let lastError;
            const waitBuffer = new Int32Array(new SharedArrayBuffer(4));
            for (let attempt = 0; attempt < 120; attempt++) {
                try {
                    fs.rmSync(tempRoot, { recursive: true, force: true });
                    return;
                } catch (error) {
                    lastError = error;
                    if (error.code !== 'EPERM' && error.code !== 'EBUSY') {
                        throw error;
                    }
                    Atomics.wait(waitBuffer, 0, 0, 100);
                }
            }
            throw lastError;
        },
    };
}
