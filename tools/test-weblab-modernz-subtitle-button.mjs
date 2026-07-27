import fs from 'node:fs';
import { fileURLToPath } from 'node:url';

// Two sources must agree:
//   project  - the versioned conf in this repo, the only file a human edits
//   deployed - what MPV-WebLab actually loads at runtime
// Asserting only the deployed file (the original behavior) misses the case
// where the project conf drifts; asserting only the project file would miss a
// deployment that was reset back to the upstream baseline. So: check that the
// two files agree, then check that the agreed value is the correct one.
const projectConf = {
    label: 'project',
    path: fileURLToPath(new URL('../mpv/modernz/modernz.conf', import.meta.url)),
};
const deployedConf = {
    label: 'deployed',
    path: 'D:\\Apps\\MPV-WebLab\\portable_config\\script-opts\\modernz.conf',
};

for (const source of [projectConf, deployedConf]) {
    if (!fs.existsSync(source.path)) {
        throw new Error(
            `WebLab ModernZ options are unavailable (${source.label} conf): ` +
            source.path);
    }
    source.text = fs.readFileSync(source.path, 'utf8');
}

// mpv's read_options() has no inline-comment syntax: everything after the
// first "=" is the value (colors such as "osc_color=#000000" rely on this).
// A duplicated key is a failure, not a last-one-wins: it means an edit landed
// twice and the effective value is no longer obvious from reading the file.
function readOption(source, name) {
    const matches = [];
    const lines = source.text.split(/\r?\n/);
    for (let i = 0; i < lines.length; i += 1) {
        const line = lines[i];
        if (/^\s*(#|$)/.test(line)) {
            continue;
        }
        const separator = line.indexOf('=');
        if (separator === -1 || line.slice(0, separator).trim() !== name) {
            continue;
        }
        matches.push({ value: line.slice(separator + 1).trim(), line: i + 1 });
    }
    if (matches.length !== 1) {
        throw new Error(
            `WebLab ModernZ option "${name}" must appear exactly once in the ` +
            `${source.label} conf (${source.path}), found ${matches.length}` +
            (matches.length > 1
                ? ` at lines ${matches.map(match => match.line).join(', ')}`
                : ''));
    }
    return matches[0].value;
}

function assertOption(name, expected, reason, { caseInsensitive = false } = {}) {
    const normalize = value => (caseInsensitive ? value.toLowerCase() : value);
    const project = normalize(readOption(projectConf, name));
    const deployed = normalize(readOption(deployedConf, name));
    if (project !== deployed) {
        throw new Error(
            `WebLab ModernZ conf drift on "${name}": ` +
            `project conf (${projectConf.path}) has "${project}" but ` +
            `deployed conf (${deployedConf.path}) has "${deployed}". ` +
            `Both must be "${expected}" -- ${reason}`);
    }
    if (project !== expected) {
        throw new Error(
            `WebLab ModernZ "${name}" is "${project}", expected "${expected}" ` +
            `-- ${reason}. Both the project conf (${projectConf.path}) and ` +
            `the deployed conf (${deployedConf.path}) are wrong.`);
    }
}

assertOption('subtitles_button', 'yes',
    'the subtitle button must be present in the OSC',
    { caseInsensitive: true });
assertOption('sub_track_mbtn_left_command',
    'script-message weblab-subtitle-menu',
    'WebLab custom panel (weblab-subtitle-menu.lua) shows readable language names ' +
    'and filters danmaku tracks; replaces the mpv.net host menu and select.lua');
assertOption('sub_track_mbtn_right_command', 'cycle sub',
    'right click must still cycle subtitle tracks');

console.log('WebLab ModernZ subtitle button behavior passed');
