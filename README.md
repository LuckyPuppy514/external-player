# <p align="center">External Player<p>

使用外部播放器播放网页中的视频

## ✨ 版本

- 标准版：只负责把网页视频送到外部播放器，适合只想外接播放的场景
- 弹幕版：在外接播放的基础上额外解析并传递弹幕，适合需要在播放器里看弹幕的场景

两个版本的安装方式相似，但实际效果不同，请按需求选择其一。

## 🧱 安装

### 1. 安装油猴插件

- [Tampermonkey](https://www.tampermonkey.net/index.php)

### 2. 安装油猴脚本

选择一个版本安装即可，不需要两个都装。

- 标准版：[External Player](external-player.user.js)
- 弹幕版：[External Player (Danmaku)](external-player-danmaku.user.js)

标准版更轻量，只做外接播放；弹幕版会在播放时额外拉取 B 站弹幕并注入播放器。

### 3. 安装 URL Scheme Handler

- [URL Scheme Handler](https://github.com/LuckyPuppy514/url-scheme-handler)

### 4. 安装弹幕版 Lua 脚本

如果你安装的是弹幕版，并且使用的是 MPV，还需要安装弹幕渲染脚本：

- [bilibili_danmaku.lua](bilibili_danmaku.lua)

把它放到 MPV 的 scripts 目录下即可。标准版不需要这一步。

## 👀 支持的网站

- [yt-dlp 支持的网站](https://github.com/yt-dlp/yt-dlp/blob/master/supportedsites.md)
- [B站](https://www.bilibili.com)
- [B站直播](https://live.bilibili.com)
- [樱花动漫](https://916dm.fans)
- [Girigiri爱动漫](https://anime.girigirilove.com) / [Girigiri爱动漫](https://anime.girigirilove.icu)
- [LIBVIO](https://www.libvio.app)
- [吐槽弹幕网](https://www.tucao.my)
- [萌番动漫馆](https://www.moepoi.net)
- [巴哈姆特](https://ani.gamer.com.tw)
- [CN影院](https://cnys.tv)
- [Anime1.me](https://anime1.me)
- [AGE动漫](https://rentry.org/agefans)

> 更多网站请自行探索，可以把网站正则添加到全局配置解析器中进行尝试

## 👏 相关仓库

- [Anime4K](https://github.com/bloc97/Anime4K)
- [mpv-player/mpv](https://github.com/mpv-player/mpv)
- [hooke007/MPV_lazy](https://github.com/hooke007/MPV_lazy)
- [hooke007/mpv.net_CM](https://github.com/hooke007/mpv.net_CM)
- [diana7127/mpv.net-DW](https://github.com/diana7127/mpv.net-DW)
- [MPV-Play-BiliBili-Comments](https://github.com/itKelis/MPV-Play-BiliBili-Comments)
- [yt-dlp/yt-dlp](https://github.com/yt-dlp/yt-dlp)
- [bilibili-API-collect](https://github.com/SocialSisterYi/bilibili-API-collect)
- [LuckyPuppy514/Play-With-MPV](https://github.com/LuckyPuppy514/Play-With-MPV)

## 😘 如何贡献

非常欢迎你的加入！[提一个 Issue](https://github.com/LuckyPuppy514/external-player/issues/new) 或者提交一个 Pull Request。

## 🃏 使用许可

[MIT](https://github.com/LuckyPuppy514/external-player/blob/main/LICENSE) © LuckyPuppy514
