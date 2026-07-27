# <p align="center">External Player<p>

使用外部播放器播放网页中的视频。

> 接手开发请先读 [`../AI-HANDOFF.md`](../AI-HANDOFF.md)：那里有两代架构的区别、
> 实测的部署现状、已知未解决问题和操作边界。本文只讲使用与构建测试。

## 当前开发边界

当前先维护稳定的本地 MPV 播放环境，再隔离验证网页调用。网页实验使用独立的
`ush-weblab://` 协议和 `D:\Apps\MPV-WebLab`，不会改动生产 `ush://`、文件关联或
`D:\Apps\MPV`。

WebLab 第一版只做一件事：校验当前页面是 HTTP(S) 地址，然后把这一条稳定网页 URL
传给隔离 MPV.NET。它不会在浏览器侧请求 B 站点播/直播接口，不传 Cookie、音视频直链、
字幕、画质、时移、弹幕或其它脚本参数。MPV 端仍使用隔离目录中原有的本地配置和
ModernZ UI；不会把新增脚本安装回生产目录。

## WebLab 构建与测试

在仓库根目录执行：

```powershell
node tools/build-weblab-userscript.mjs --output <new-output-path>
node tools/test-first-round-runner.mjs
```

构建器拒绝覆盖原 userscript，也不会修改生产脚本。当前回归包含 URL 编码、危险地址拒绝、
日志脱敏、协议处理器边界、隔离播放器目标和设置同步检查。

回归还会用 `tools/mpv-lua-probe` 在一次性临时 config-dir 的无窗口 libmpv 实例里加载
`mpv/*.lua`，捕获语法和加载期运行时错误，并跑 `tools/lua-tests/` 下的定向断言脚本
（base64 清单解码等价、弹幕 render 原地压缩等价、周期定时器 kill/resume 语义）。
探针不读写用户真实 MPV 配置，也不会创建播放器窗口；它同时会自检能否发现坏脚本，
避免"没报错"被误当成通过。单独运行：

```powershell
node tools\test-mpv-lua-scripts.mjs
```

后台配置探针使用本地样例和 `vo=null` / `ao=null`，不显示播放器窗口：

```powershell
$env:PATH = "D:\Apps\MPV-WebLab;$env:PATH"
dotnet run --project tools/mpv-config-probe/mpv-config-probe.csproj -- D:\Apps\MPV-WebLab\portable_config D:\AI\workshop\MPV网页端\recovery-state\protocol-lab-C-20260725-152000\sample-640x360.mp4 D:\AI\workshop\MPV网页端\recovery-state\protocol-lab-C-20260725-152000
```

探针会删除原始日志，只留下脱敏日志和结果 JSON。`D:\Downloads\MPV` 是只读原始基线，
不要在其中安装脚本或覆盖配置。

## 安装

### 1. 安装油猴插件

- [Tampermonkey](https://www.tampermonkey.net/index.php)

### 2. 安装脚本

稳定生产体验继续使用原有懒人包和生产 userscript。网页实验只安装构建出来的
`external-player.weblab.user.js`，并确认脚本名称带有 `WebLab`，避免和生产脚本同时启用。

### 3. 隔离协议

WebLab 的协议处理器和 `config.json` 位于 `D:\Apps\MPV-WebLab\url-scheme-handler-lab`。
它只允许启动同一隔离目录下的 `mpvnet.exe`。不要把 WebLab 配置复制回生产 MPV，
也不要重新关联生产视频文件格式。

## 回滚

停用 WebLab userscript 即可停止网页实验；生产 userscript 和 `ush://` 不受影响。
如果需要撤销隔离协议，只删除本次建立的 `HKCU\Software\Classes\ush-weblab` 项，
并以 `recovery-state\protocol-lab-C-20260725-152000\ush-weblab-before.reg` 为依据恢复。
不要删除或覆盖 `HKCU\Software\Classes\ush` 以及生产 MPV 文件。

## 支持的网站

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

生产脚本的完整站点解析和实验功能仍属于未完成开发，不代表已通过真实端到端验证。

## 相关仓库

- [Anime4K](https://github.com/bloc97/Anime4K)
- [mpv-player/mpv](https://github.com/mpv-player/mpv)
- [hooke007/MPV_lazy](https://github.com/hooke007/MPV_lazy)
- [hooke007/mpv.net_CM](https://github.com/hooke007/mpv.net_CM)
- [diana7127/mpv.net-DW](https://github.com/diana7127/mpv.net-DW)
- [MPV-Play-BiliBili-Comments](https://github.com/itKelis/MPV-Play-BiliBili-Comments)
- [yt-dlp/yt-dlp](https://github.com/yt-dlp/yt-dlp)
- [bilibili-API-collect](https://github.com/SocialSisterYi/bilibili-API-collect)
- [LuckyPuppy514/Play-With-MPV](https://github.com/LuckyPuppy514/Play-With-MPV)

## 许可证

[MIT](https://github.com/LuckyPuppy514/external-player/blob/main/LICENSE) © LuckyPuppy514
