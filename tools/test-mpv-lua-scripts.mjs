// 在隔离的无窗口 libmpv 实例中加载工程内的 MPV Lua 脚本，捕获语法错误和加载期
// 运行时错误，并跑 tools/lua-tests 下的定向断言脚本。
//
// 依赖：dotnet SDK 与隔离的 D:\Apps\MPV-WebLab（提供 libmpv-2.dll）。这两项与
// 套件中其它 WebLab 检查一致。探针使用一次性临时 config-dir，不读写用户的真实
// MPV 配置，也不会创建播放器窗口。

import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const projectDirectory = fileURLToPath(new URL('../', import.meta.url));
const probeProject = path.join(projectDirectory, 'tools', 'mpv-lua-probe', 'mpv-lua-probe.csproj');
const probeAssembly = path.join(
    projectDirectory, 'tools', 'mpv-lua-probe', 'bin', 'Release', 'net9.0', 'mpv-lua-probe.dll');
const libmpvDirectory = 'D:\\Apps\\MPV-WebLab';

if (!fs.existsSync(path.join(libmpvDirectory, 'libmpv-2.dll'))) {
    throw new Error('isolated libmpv is unavailable');
}

const probeEnvironment = {
    ...process.env,
    PATH: `${libmpvDirectory}${path.delimiter}${process.env.PATH ?? ''}`,
};

if (!fs.existsSync(probeAssembly)) {
    const build = spawnSync(
        'dotnet',
        ['build', probeProject, '-c', 'Release', '-v', 'q', '--nologo'],
        { cwd: projectDirectory, encoding: 'utf8', windowsHide: true });
    if (build.error || build.status !== 0 || !fs.existsSync(probeAssembly)) {
        throw new Error('mpv Lua probe build failed');
    }
}

function runProbe(probeArguments) {
    const result = spawnSync(
        'dotnet',
        [probeAssembly, ...probeArguments],
        { cwd: projectDirectory, encoding: 'utf8', windowsHide: true, env: probeEnvironment });
    if (result.error) {
        throw new Error('mpv Lua probe did not run');
    }
    let report;
    try {
        report = JSON.parse(String(result.stdout || ''));
    } catch {
        throw new Error('mpv Lua probe produced no report');
    }
    return { status: result.status, report };
}

const scripts = [
    ...fs
        .readdirSync(path.join(projectDirectory, 'mpv'))
        .filter(name => name.endsWith('.lua'))
        .map(name => path.join('mpv', name)),
    ...fs
        .readdirSync(path.join(projectDirectory, 'mpv', 'weblab'))
        .filter(name => name.endsWith('.lua'))
        .map(name => path.join('mpv', 'weblab', name)),
];
if (scripts.length === 0) {
    throw new Error('no MPV Lua scripts were found');
}

// 1. 全部生产脚本必须无错加载
const load = runProbe(scripts);
if (load.status !== 0 || load.report.ErrorCount !== 0) {
    throw new Error(`MPV Lua scripts reported load errors: ${JSON.stringify(load.report.Errors)}`);
}
if (load.report.ScriptsObservedInLog !== scripts.length) {
    throw new Error('not every MPV Lua script was observed loading');
}

// 2. 定向断言脚本
const assertionScripts = fs
    .readdirSync(path.join(projectDirectory, 'tools', 'lua-tests'))
    .filter(name => name.endsWith('.lua'))
    .map(name => path.join('tools', 'lua-tests', name));
if (assertionScripts.length === 0) {
    throw new Error('no Lua assertion scripts were found');
}
for (const assertionScript of assertionScripts) {
    const assertion = runProbe([assertionScript]);
    if (assertion.status !== 0 || assertion.report.ErrorCount !== 0) {
        throw new Error(
            `${assertionScript} failed: ${JSON.stringify(assertion.report.Errors)}`);
    }
    // 异步断言脚本必须真的跑到最后一步，否则"没报错"等于没测
    if (!Array.isArray(assertion.report.PassMarkers) || assertion.report.PassMarkers.length === 0) {
        throw new Error(`${assertionScript} did not reach its PASS marker`);
    }
}

// 3. 探针必须真的能发现坏脚本，否则前两步的通过没有意义
const mutantDirectory = fs.mkdtempSync(path.join(process.env.TEMP || '.', 'mpv-lua-mutant-'));
try {
    const syntaxMutant = path.join(mutantDirectory, 'syntax-mutant.lua');
    fs.writeFileSync(syntaxMutant, 'local value = 1\nif value then\n', 'utf8');
    if (runProbe([syntaxMutant]).status === 0) {
        throw new Error('mpv Lua probe failed to detect a syntax error');
    }

    const runtimeMutant = path.join(mutantDirectory, 'runtime-mutant.lua');
    fs.writeFileSync(runtimeMutant, 'local missing = nil\nprint(missing.field)\n', 'utf8');
    if (runProbe([runtimeMutant]).status === 0) {
        throw new Error('mpv Lua probe failed to detect a runtime error');
    }
} finally {
    fs.rmSync(mutantDirectory, { recursive: true, force: true });
}

// 4. 弹幕渲染回路必须在真实 playback-time 推进下真正跑起来
const danmakuScript = path.join('mpv', 'bilibili-danmaku.lua');
if (fs.existsSync(path.join(projectDirectory, danmakuScript))) {
    const scenario = runProbe(['--danmaku-live', danmakuScript]);
    const detail = scenario.report.Scenario;
    if (scenario.status !== 0 || !detail?.Ok) {
        throw new Error(`danmaku render loop probe failed: ${JSON.stringify(scenario.report)}`);
    }
    if (!detail.PlaybackAdvanced || detail.DanmakuCount <= 0) {
        throw new Error('danmaku render loop probe did not exercise playback');
    }
}

const output = JSON.stringify(load.report);
if (/https?:\/\/|ush:\/\/|cookie|token/i.test(output)) {
    throw new Error('mpv Lua probe output exposed request details');
}

console.log('MPV Lua script checks passed');
