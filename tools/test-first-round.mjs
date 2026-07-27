import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const projectDirectory = fileURLToPath(new URL('../', import.meta.url));
const checks = [
    { name: 'userscript syntax', args: ['--check', './external-player.user.js'] },
    { name: 'URL-only behavior', args: ['./tools/test-url-only-launch.mjs'] },
    { name: 'Bilibili stable URL behavior', args: ['./tools/test-bilibili-stable-url-launch.mjs'] },
    { name: 'unsafe URL rejection', args: ['./tools/test-url-launch-rejection.mjs'] },
    { name: 'navigation URL log redaction', args: ['./tools/test-userscript-navigation-log-redaction.mjs'] },
    { name: 'parser match log redaction', args: ['./tools/test-userscript-parser-log-redaction.mjs'] },
    { name: 'launch argument log redaction', args: ['./tools/test-userscript-launch-log-redaction.mjs'] },
    { name: 'parser error log redaction', args: ['./tools/test-userscript-error-log-redaction.mjs'] },
    { name: 'WebLab userscript generator', args: ['./tools/test-weblab-userscript-build.mjs'] },
    { name: 'WebLab site allowlist', args: ['./tools/test-weblab-site-allowlist.mjs'] },
    { name: 'WebLab UI isolation', args: ['./tools/test-weblab-ui-isolation.mjs'] },
    { name: 'WebLab ModernZ single window controls', args: ['./tools/test-weblab-modernz-window-controls.mjs'] },
    { name: 'WebLab ModernZ subtitle button', args: ['./tools/test-weblab-modernz-subtitle-button.mjs'] },
    { name: 'WebLab public website subtitle options', args: ['./tools/test-weblab-web-subtitle-options.mjs'] },
    { name: 'WebLab handler windowless subsystem', args: ['./tools/test-weblab-handler-subsystem.mjs'] },
    { name: 'WebLab player normal window startup', args: ['./tools/test-weblab-player-window-startup.mjs'] },
    { name: 'WebLab handler Shell normalization', args: ['./tools/test-weblab-handler-shell-normalization.mjs'] },
    { name: 'WebLab sanitized recorder smoke mode', args: ['./tools/test-argv-recorder-sanitized-smoke.mjs'] },
    { name: 'WebLab public page URL validation', args: ['./tools/test-weblab-public-page-url-validation.mjs'] },
    { name: 'WebLab handler process', args: ['./tools/test-weblab-handler-process.mjs'] },
    { name: 'WebLab YouTube credential extension', args: ['./tools/test-weblab-youtube-cookie-extension.mjs'] },
    { name: 'WebLab YouTube credential native host', args: ['./tools/test-weblab-youtube-cookie-native-host.mjs'] },
    { name: 'WebLab YouTube extractor wrapper', args: ['./tools/test-weblab-ytdlp-wrapper.mjs'] },
    { name: 'WebLab deployed player target', args: ['./tools/test-weblab-player-target.mjs'] },
    { name: 'WebLab handler rejection', args: ['./tools/test-weblab-handler-rejection.mjs'] },
    { name: 'WebLab handler size limits', args: ['./tools/test-weblab-handler-size-limits.mjs'] },
    { name: 'WebLab handler path isolation', args: ['./tools/test-weblab-handler-path-isolation.mjs'] },
    { name: 'Bilibili manifest regression', args: ['./tools/test-bilibili-vod-manifest.mjs'] },
    { name: 'MPV Lua script load and render checks', args: ['./tools/test-mpv-lua-scripts.mjs'] },
    { name: 'path-isolation test syntax', args: ['--check', './tools/test-weblab-handler-path-isolation.mjs'] },
    { name: 'setting sync check', args: ['./tools/sync-setting.mjs', '--check'] },
];

let passed = 0;
for (const check of checks) {
    const result = spawnSync(process.execPath, check.args, {
        cwd: projectDirectory,
        encoding: 'utf8',
        windowsHide: true,
    });

    if (result.status !== 0) {
        console.error(`FAIL ${check.name}`);
        process.exitCode = 1;
        break;
    }

    passed++;
    console.log(`PASS ${check.name}`);
}

if (passed === checks.length) {
    console.log(`${passed}/${checks.length} checks passed`);
}
