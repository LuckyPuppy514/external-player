import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const launchScript = fileURLToPath(
    new URL('./launch-weblab-public-page.mjs', import.meta.url));
const diagnosticScript = fileURLToPath(
    new URL('./test-weblab-public-page.ps1', import.meta.url));
const unusedEvidenceDirectory = fileURLToPath(
    new URL('./nonexistent-public-page-evidence', import.meta.url));

const stablePartUrl =
    'https://www.bilibili.com/video/BV1Synthetic12/?p=12';
const unstableTrackingUrl =
    'https://www.bilibili.com/video/BV1Synthetic12/?p=12&spm_id_from=synthetic';
const invalidPartUrl =
    'https://www.bilibili.com/video/BV1Synthetic12/?p=0';

function runNodeValidator(pageUrl) {
    return spawnSync(process.execPath, [
        launchScript,
        '--validate-only',
        pageUrl,
    ], {
        encoding: 'utf8',
        windowsHide: true,
    });
}

function runPowerShellValidator(pageUrl) {
    return spawnSync('powershell.exe', [
        '-NoProfile',
        '-NonInteractive',
        '-ExecutionPolicy',
        'Bypass',
        '-File',
        diagnosticScript,
        '-EvidenceDirectory',
        unusedEvidenceDirectory,
        '-PageUrl',
        pageUrl,
        '-ValidateOnly',
    ], {
        encoding: 'utf8',
        windowsHide: true,
    });
}

function assertSanitized(result, name) {
    const output = `${result.stdout || ''}\n${result.stderr || ''}`;
    if (/https?:\/\/|synthetic|ush(?:-weblab)?:\/\/|cookie|token/i.test(output)) {
        throw new Error(`${name}: validator output exposed request details`);
    }
    return output;
}

for (const [name, runValidator] of [
    ['Node launcher', runNodeValidator],
    ['PowerShell diagnostic', runPowerShellValidator],
]) {
    const accepted = runValidator(stablePartUrl);
    const acceptedOutput = assertSanitized(accepted, name);
    if (accepted.status !== 0 ||
        !acceptedOutput.includes('WebLab public page URL validation passed')) {
        throw new Error(`${name}: stable video part URL was rejected`);
    }

    for (const rejectedUrl of [unstableTrackingUrl, invalidPartUrl]) {
        const rejected = runValidator(rejectedUrl);
        assertSanitized(rejected, name);
        if (rejected.status === 0) {
            throw new Error(`${name}: unstable video part URL was accepted`);
        }
    }
}

console.log('WebLab public page URL validation behavior passed');
