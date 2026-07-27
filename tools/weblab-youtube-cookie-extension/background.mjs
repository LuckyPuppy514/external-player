import {
    isSiteCookieDomain,
    serializeSiteCookies,
} from './cookie-export.mjs';

// 每个站点独立导出：独立告警、独立 native 消息，宿主按 site 分文件写入。
const SITES = [
    { site: 'youtube', queryDomain: 'youtube.com' },
    { site: 'bilibili', queryDomain: 'bilibili.com' },
];
const EXPORT_DELAY_MILLISECONDS = 5000;
const NATIVE_HOST_NAME = 'mpv_weblab_youtube_cookie_sync';

function alarmName(site) {
    return `export-${site}-cookies`;
}

function scheduleExport(site, delay = EXPORT_DELAY_MILLISECONDS) {
    chrome.alarms.create(alarmName(site), {
        when: Date.now() + delay,
    });
}

function scheduleAllExports(delay) {
    for (const entry of SITES) {
        scheduleExport(entry.site, delay);
    }
}

async function exportSiteCookies(entry) {
    const cookies = await chrome.cookies.getAll({ domain: entry.queryDomain });
    const text = serializeSiteCookies(entry.site, cookies);
    const response = await chrome.runtime.sendNativeMessage(NATIVE_HOST_NAME, {
        version: 1,
        site: entry.site,
        cookiesText: text,
    });
    if (response?.ok !== true) {
        throw new Error('Native cookie sync failed');
    }
}

chrome.runtime.onInstalled.addListener(() => scheduleAllExports(250));
chrome.runtime.onStartup.addListener(() => scheduleAllExports(250));
chrome.cookies.onChanged.addListener(changeInfo => {
    for (const entry of SITES) {
        if (isSiteCookieDomain(entry.site, changeInfo?.cookie?.domain)) {
            scheduleExport(entry.site);
        }
    }
});
chrome.alarms.onAlarm.addListener(async alarm => {
    const entry = SITES.find(candidate => alarmName(candidate.site) === alarm?.name);
    if (!entry) {
        return;
    }
    try {
        await exportSiteCookies(entry);
    } catch {
        // Cookie data and export errors must never be printed.
    }
});
