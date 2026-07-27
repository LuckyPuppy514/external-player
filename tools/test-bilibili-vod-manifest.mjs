import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';
import { gunzipSync } from 'node:zlib';

const source = fs.readFileSync(new URL('../external-player.user.js', import.meta.url), 'utf8');
const page = 'https://www.bilibili.com/video/BV1TEST1234/';
const context = {
    console,
    navigator: { language: 'zh-CN', userLanguage: 'zh-CN' },
    location: { href: page, origin: 'https://www.bilibili.com' },
    localStorage: {},
    GM_getValue: () => undefined,
    GM_setValue: () => undefined,
    setInterval: () => 0,
    clearInterval: () => undefined,
    setTimeout: () => 0,
    clearTimeout: () => undefined,
    TextEncoder,
    URL,
    URLSearchParams,
    btoa: value => Buffer.from(value, 'binary').toString('base64'),
    atob: value => Buffer.from(value, 'base64').toString('binary'),
};
context.window = context;
context.self = context;
context.top = context;
context.parent = context;
context.window.top = context;
context.window.history = { length: 2 };
context.window.open = value => {
    context.__openedUrl = value;
};
context.window.trustedTypes = {
    createPolicy: () => ({
        createHTML: value => value,
        createScript: value => value,
    }),
};
context.document = {
    title: 'Bilibili manifest test',
    head: {},
    body: {},
};

vm.createContext(context);
vm.runInContext(`${source}\n
currentUrl = ${JSON.stringify(page)};
const testParser = new PARSER.BILIBILI();
const testStreams = [127, 126, 125, 120, 116, 112, 80, 74, 64, 32].flatMap(quality => [7, 12, 13].map(codec => ({
    q: String(quality),
    c: String(codec),
    w: quality === 80 ? 1920 : 1280,
    h: quality === 80 ? 1080 : 720,
    f: '30.000',
    u: 'https://example.invalid/video-' + quality + '-' + codec
        + '.m4s?deadline=4102444800&token=' + 'x'.repeat(600)
})));
currentMedia.bilibili.playlist = Array.from({ length: 94 }, (_, index) => [
    'BV1TEST' + String(index).padStart(4, '0'),
    'AI大模型课程第' + String(index + 1) + '集：这是用于清单容量测试的较长标题'
]);
const testSelected = testParser.selectDashVideo(testStreams, '127', '12');
const testSelected720 = testParser.selectDashVideo(testStreams, '64', '12');
const testManifest = testParser.buildVodManifest(
    '123',
    '456',
    { support_formats: [
        { quality: 80, new_description: '1080P 高清' },
        { quality: 64, new_description: '720P 高清' }
    ] },
    testStreams,
    'https://example.invalid/audio.m4s?deadline=4102444800',
    testSelected,
    '12'
);
globalThis.__vodManifestTest = {
    selected: testSelected,
    selected720: testSelected720,
    encoded: testManifest
};

const stableParser = new PARSER.BILIBILI();
stableParser.getVideoInfoByBvid = async () => ({
    aid: '123', cid: '456', title: 'Stable URL test', playlist: []
});
stableParser.getSubtitle = async () => ({
    u: 'https://example.invalid/subtitle.json',
    l: 'zh-Hans',
    n: '简体中文',
    fallback: 'https://example.invalid/legacy-subtitle.srt'
});
stableParser.getDash = async () => {
    currentMedia.bilibili.vodManifest = 'encoded-manifest';
    return {
        video: 'https://example.invalid/direct-video.m4s',
        audio: 'https://example.invalid/direct-audio.m4s'
    };
};
currentConfig = {
    global: {
        parser: {
            bilibili: { preferredCodec: '12', preferredQuality: '127', preferredSubtitle: 'zh-Hans' }
        }
    }
};
currentPlayer = { playEvent: 'media.audio' };
globalThis.__stableUrlTest = stableParser.parseVideo().then(() => ({
    video: currentMedia.video,
    audio: currentMedia.audio,
    subtitle: currentMedia.subtitle,
    bilibiliSubtitle: currentMedia.bilibili.subtitle,
    manifest: currentMedia.bilibili.vodManifest
}));

launchMpvPlayer({ name: 'MPVNET' }, {
    video: currentUrl,
    webpage: currentUrl,
    audio: undefined,
    subtitle: undefined,
    origin: undefined,
    referer: undefined,
    cookie: undefined,
    title: 'Protocol argument test',
    time: undefined,
    ytdlp: { quality: undefined, networkProxy: undefined },
    bilibili: {
        cid: '456',
        roomId: undefined,
        vodManifest: 'encoded-manifest'
    }
}, { networkProxy: undefined });`, context, { timeout: 10000 });

const result = context.__vodManifestTest;
const stable = await context.__stableUrlTest;
assert.equal(result.selected.q, '127');
assert.equal(result.selected.c, '12');
assert.equal(result.selected720.q, '64');
assert.equal(result.selected720.c, '12');
assert.ok(result.encoded.length > 0 && result.encoded.length < 22000);

const decoded = JSON.parse(Buffer.from(result.encoded, 'base64url').toString('utf8'));
assert.equal(decoded.v, 1);
assert.equal(decoded.k, 'BV1TEST1234');
assert.equal(decoded.s.q, '127');
assert.equal(decoded.s.c, '12');
assert.equal(decoded.n['80'], '1080P 高清');
assert.ok(decoded.q.length <= 30);
assert.equal(decoded.l.length, 94);
assert.equal(stable.video, page);
assert.equal(stable.audio, undefined);
assert.equal(stable.subtitle, undefined);
assert.equal(stable.bilibiliSubtitle.u, 'https://example.invalid/subtitle.json');
assert.equal(stable.manifest, 'encoded-manifest');
assert.match(source, /bilibili_live_quality-room_id/);

const protocolPayload = context.__openedUrl.split('?')[1];
const protocolArgs = gunzipSync(Buffer.from(protocolPayload, 'base64')).toString('utf8');
assert.equal(protocolArgs, `"${page}"`);
assert.doesNotMatch(protocolArgs, /--script-opts/);
assert.doesNotMatch(protocolArgs, /--ytdl-format/);

console.log(`Bilibili VOD manifest test passed (${result.encoded.length} chars)`);
