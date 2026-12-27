# Windows 试用版

Windows 试用版是独立的 WPF + WebView2 客户端，暂不替换 macOS 版本。

当前试用原型可以在应用窗口中打开 B 站，并将字幕显示在置顶悬浮窗口。检测到可用字幕轨时会自动开启，优先选择中文 AI 字幕；悬浮窗会在匹配请求开始时先显示从视频标题推断的歌名/歌手，匹配完成后更新为歌词库确认的信息。匹配期间先显示 B 站字幕，匹配成功后改为同步歌词并关闭播放器内字幕，未匹配成功则继续使用 B 站字幕。歌词匹配会从视频标题提取歌名和可能的歌手线索，并结合标题、歌手和时长排序；候选不够明确时会提供手动选择。匹配成功后若还有多个候选，主窗口会保留「更换歌词版本」入口，允许随时切换。歌词匹配需要网络访问 LRCLIB；视频标题会作为搜索词发送给该服务。悬浮字幕右侧的把手可用于拖动位置；视频默认开启声音，主窗口的「开启声音 / 静音」按钮可手动切换。

尚未移植的能力包括本机 Whisper 语音识别、完整的网易云/QQ 音乐匹配、设置持久化、开机启动和代理直连。悬浮字幕和小窗模式目前定位在主显示器。

## 试用

首次安装请从 [Windows Preview Release](https://github.com/YourSonnet18/Bili-Listen/releases/tag/windows-preview-v0.1.0) 下载 `Bili-Listen-Windows-x64-full.zip` 并完整解压。后续更新下载同一 Release 中单独提供的 `BiliListen.Windows.exe`，复制到完整程序文件夹并覆盖旧 EXE；不要单独运行更新 EXE。其他 WebView2/WPF 运行文件继续使用原有版本，旁边的 WebView2 登录数据也会保留。首次运行需要安装或更新 Microsoft Edge WebView2 Runtime；应用内的 B 站登录数据保存在当前 Windows 用户的 WebView2 配置目录中。每次开发构建的 EXE-only artifact 仍可从 GitHub Actions 的 `Windows preview` 工作流下载。

试用时在 B 站播放视频；如有可用字幕轨，应用会自动开启，字幕显示在桌面底部。鼠标移到悬浮字幕区域（包括文字周围的空白）时会出现拖动把手，拖动即可移动。匹配到歌曲时，悬浮字幕上方会显示歌名和歌手；未匹配时会显示视频标题。主窗口的「字幕 - / 字幕 +」调整字号，「字幕颜色」循环切换白/黄/青色，「隐藏底色 / 显示底色」切换半透明黑底；「小窗模式」可将字幕缩到桌面右下角。歌词匹配最多等待 25 秒，超时会显示明确提示。如需静音，可点主窗口的「静音」。关闭应用会同时关闭悬浮字幕窗。

## 开发构建

需要 Windows、.NET 10 SDK 和 Microsoft Edge WebView2 Runtime：

```powershell
dotnet publish windows/BiliListen.Windows/BiliListen.Windows.csproj `
  --configuration Release `
  --runtime win-x64 `
  --self-contained true `
  -p:PublishSingleFile=true `
  --output publish
```
