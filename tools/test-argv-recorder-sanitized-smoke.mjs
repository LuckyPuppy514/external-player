import fs from 'node:fs';
import path from 'node:path';
import { spawnSync } from 'node:child_process';

const labDirectory = 'D:\\Apps\\MPV-WebLab\\url-scheme-handler-lab';
const recorderPath = path.join(labDirectory, 'argv-recorder.exe');
const armPath = path.join(labDirectory, 'protocol-smoke.arm');
const receiptPath = path.join(labDirectory, 'protocol-smoke-receipt.json');
const syntheticUrl = 'https://example.invalid/weblab-protocol-smoke?case=synthetic';

if (!fs.existsSync(recorderPath)) {
    throw new Error('WebLab argv recorder is unavailable');
}
if (fs.existsSync(armPath) || fs.existsSync(receiptPath)) {
    throw new Error('WebLab sanitized smoke files already exist');
}

const childEnvironment = {
    SystemRoot: process.env.SystemRoot,
    WINDIR: process.env.WINDIR,
    TEMP: process.env.TEMP,
    TMP: process.env.TMP,
};

try {
    const unarmed = spawnSync(recorderPath, [syntheticUrl], {
        encoding: 'utf8',
        env: childEnvironment,
        timeout: 10000,
        windowsHide: true,
    });
    if (unarmed.error || unarmed.status !== 2 || fs.existsSync(receiptPath)) {
        throw new Error('unarmed recorder did not remain inactive');
    }

    fs.writeFileSync(armPath, '', { flag: 'wx' });
    const armed = spawnSync(recorderPath, [syntheticUrl], {
        encoding: 'utf8',
        env: childEnvironment,
        timeout: 10000,
        windowsHide: true,
    });
    if (armed.error || armed.status !== 0 ||
        fs.existsSync(armPath) || !fs.existsSync(receiptPath)) {
        throw new Error('armed recorder did not create a one-time receipt');
    }

    const receiptText = fs.readFileSync(receiptPath, 'utf8');
    if (/https?:\/\/|example\.invalid|weblab-protocol-smoke/i.test(receiptText)) {
        throw new Error('sanitized recorder receipt exposed the synthetic URL');
    }
    const receipt = JSON.parse(receiptText);
    if (receipt.argumentCount !== 1 || receipt.exactSyntheticArgument !== true) {
        throw new Error('sanitized recorder receipt did not confirm the exact fixture');
    }
} finally {
    fs.rmSync(armPath, { force: true });
    fs.rmSync(receiptPath, { force: true });
}

console.log('WebLab sanitized recorder smoke mode passed');
