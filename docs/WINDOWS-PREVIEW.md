# Windows 试用版

Windows 试用版是独立的 WPF + WebView2 客户端，暂不替换 macOS 版本。

当前试用原型可以在应用窗口中打开 B 站，并将网页播放器自身显示的字幕复制到置顶悬浮窗口。没有 B 站字幕时，会尝试用视频标题从 LRCLIB 匹配同步歌词。需要网络访问 LRCLIB；视频标题会作为搜索词发送给该服务。没有匹配到歌词的视频暂时不会生成字幕。悬浮字幕右侧的把手可用于拖动位置；视频默认开启声音，主窗口的「开启声音 / 静音」按钮可手动切换。

尚未移植的能力包括歌曲歌词匹配、本机 Whisper 语音识别、设置迁移、开机启动和代理直连。悬浮字幕目前定位在主显示器底部。

## 试用

从 GitHub Actions 的 `Windows preview` 工作流下载 `Bili-Listen-Windows-x64` artifact。只需解压一次下载的 artifact，然后直接运行其中的 `BiliListen.Windows.exe`。首次运行需要安装或更新 Microsoft Edge WebView2 Runtime；应用内的 B 站登录数据保存在当前 Windows 用户的 WebView2 配置目录中。

试用时在 B 站播放有字幕的视频，并在播放器中开启字幕。字幕会显示在桌面底部；拖动字幕右侧把手可以移动位置。主窗口的「字幕 - / 字幕 +」调整字号，「字幕颜色」循环切换白/黄/青色，「隐藏底色 / 显示底色」切换半透明黑底；字号、颜色和底色默认值为每次启动的高对比度设置。如需静音，可点主窗口的「静音」。关闭应用会同时关闭悬浮字幕窗。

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
