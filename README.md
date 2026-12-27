# Bili Listen（B站桌面字幕）

把哔哩哔哩里正在播放的声音，变成悬浮在桌面上的字幕——**一边办公，一边听**。

| macOS 听歌：自动匹配字幕，逐字高亮 | macOS 听讲解：自动生成字幕，中文、英文都可以 |
| --- | --- |
| ![听歌时的桌面字幕](docs/images/lyrics.jpg) | ![讲解类视频的字幕和功能菜单](docs/images/captions.jpg) |

> Bili Listen 是一个把 B 站播放内容显示为桌面悬浮字幕的项目。目前提供 macOS 客户端和 Windows x64 试用客户端；两个平台独立实现，功能与成熟度有所不同。

## 为什么做这个

我经常用哔哩哔哩听歌、听音频（歌曲合集、讲解、访谈、纪录片……），但希望能把"正在听的内容"直接显示到桌面上，这样一边办公一边听，不用来回切换窗口去看字幕。

市面上的桌面歌词软件基本都是配合音乐 App 用的，在 B 站听歌、听讲座就用不上了。基于上述动机和需求，开发了这个软件：只要在软件自带的窗口里打开 B 站，字幕就会自动悬浮在屏幕下方，跟着播放滚动。

## macOS 版

macOS 客户端是目前功能较完整的版本，已在 Apple 芯片 Mac 上测试。

### 能做什么

- **听歌**：自动到网易云音乐、QQ 音乐、LRCLIB 匹配字幕，跟着演唱逐字高亮。
- **歌曲合集**：分 P 的歌曲合集，以及"一个视频里连着唱很多首歌"的合集，都能一首一首对上。
- **听讲解、访谈、科普**：用本机语音识别生成字幕，中文、英文都支持，声音不会上传。
- **可以随心调整**：字幕颜色（8 套配色，也可以用调色盘自己调）、字号、位置、双语显示、字幕提前/延后。
- **字幕不对时**：可以手动搜索并选择正确的版本，软件会记住。
- **不挡事**：播放窗口可以关掉，音乐继续放；字幕可以锁定，鼠标能点穿它。

### 下载安装（推荐，不用懂编程）

**系统要求**：Apple 芯片的 Mac（M1 / M2 / M3 / M4），macOS 13 或更新版本（实际只在 macOS 15 上测试过）。

1. 在本仓库的 **Releases** 页面下载名字像 `Bili-Listen-vX.Y.Z-macos-Apple-Silicon.zip` 的文件。
2. 解压，把「B站桌面字幕」拖进「应用程序」文件夹。
3. 第一次打开时，因为软件没有经过苹果公证，系统会拦一下。任选一种方法处理：
   - **方法一（不用敲命令）**：先双击打开一次（会被拦下，这是正常的），然后打开「系统设置」→「隐私与安全性」，往下滚动找到关于「B站桌面字幕」的提示，点「**仍要打开**」。
   - **方法二（终端）**：打开「终端」，粘贴下面这行并回车，然后正常双击打开：
     ```bash
     xattr -dr com.apple.quarantine "/Applications/B站桌面字幕.app"
     ```
4. 打开软件，会看到一个浏览器窗口，里面就是 B 站。

> 语音识别模型（约 1.6 GB）不需要单独下载：第一次播放讲解类视频时，软件会询问是否下载，只需下载一次，识别完全在本机完成。

### 怎么使用（三步）

1. 在软件自带的窗口里打开 B 站，像平时一样找视频、点播放。第一次可以在窗口里登录 B 站，登录状态会保留。
2. 字幕会自动悬浮在屏幕下方，跟着播放滚动。播放窗口可以关掉或最小化，音乐不会停。
3. 屏幕右上角菜单栏的「音符」图标：**左键**显示/隐藏播放窗口，**右键**打开功能菜单（字号、颜色、双语、字幕提前/延后、手动搜索、开机自启等）。

桌面字幕本身：用鼠标拖动可以移动位置（会自动记住）；双击可以锁定，锁定后鼠标能点穿它；右键也能打开功能菜单。

### 常见问题（macOS）

**为什么要用软件自带的窗口播放，不能直接用 Chrome？**
macOS 15.4 之后，苹果不再允许第三方程序读取 Chrome、Safari 里正在播放的内容。只有在软件自己的窗口里播放，字幕才能同步。这个窗口就是完整的 B 站网页，登录、收藏、弹幕、倍速等功能都能正常使用。

**开着代理软件（Clash 等）时打不开视频，窗口里显示"出错啦"？**
B 站会拦截从代理发出的请求。在菜单栏音符图标上点**右键**，勾选「**直连 B 站（不使用系统代理）**」，软件就会直接连接 B 站，页面会自动重新加载。取消直连后需要重启一次软件（软件会提示，并可一键重启）。

**听了 QQ 音乐上才有的歌，字幕搜不到？**
如果开着代理软件，QQ 音乐的接口可能会拒绝请求（软件自己的请求也可能走了代理）。打开上面的「直连 B 站」开关即可解决；网易云和 LRCLIB 不受影响。

**第一次看讲解类视频，字幕要等多久？**
字幕是按每 5 分钟一段来识别的，一段大约需要 1 分钟。所以第一次看（或跳到还没看过的位置）时，字幕大约 1 分钟后开始出现，之后边播边补全；做过的视频会记住，下次立即显示。听歌不需要这一步。

**字幕和声音差几秒？**
菜单栏音符图标 → 右键 →「字幕提前 0.5 秒」或「字幕延后 0.5 秒」，多点几次直到对上，软件会为这个视频记住调整量。

**字幕不对？**
菜单栏音符图标 → 右键 →「搜索字幕…」，输入歌名或歌手，双击正确的版本即可，软件会记住这个选择。

**字幕个别字听错了？**
语音识别不可能百分之百准确，专有名词、快语速的地方容易出错；歌曲类会尽量换成网易云音乐 / QQ 音乐 / LRCLIB 里的标准字幕。

**纯音乐、伴奏**
没有可显示的字幕（本来就没有人声），不显示。

**我的数据安全吗？**
macOS 客户端会在匹配字幕、读取视频信息时请求 B 站、网易云音乐、QQ 音乐和 LRCLIB 的接口；语音识别在本机完成，视频声音不会上传。Windows 试用版会访问 B 站与 LRCLIB，视频标题会作为歌词搜索词发送给 LRCLIB；它目前不提供本机语音识别。

## Windows 版（试用）

Windows 客户端使用 WPF 和 Microsoft Edge WebView2 打开 B 站。目前是早期试用原型，只支持 Windows x64；功能和稳定性尚不及 macOS 版。

### 首次安装

1. 在本仓库的 **Releases** 页面找到最新的 Windows Preview，下载 `Bili-Listen-Windows-x64-full.zip`。如果尚未发布 Windows 完整安装包，请先查看本仓库 **Actions → Windows preview** 工作流；工作流 artifact 是更新包，不能用于首次安装。
2. 将 ZIP 解压到一个固定文件夹（例如「下载」以外的位置），不要只运行 ZIP 里的文件。
3. 运行 `BiliListen.Windows.exe`。首次启动需要安装 Microsoft Edge WebView2 Runtime；若系统提示安装，请按提示完成后重开程序。
4. 在程序窗口里登录 B 站并播放视频。登录状态会保存在该 Windows 用户的 WebView2 数据目录中。

### 更新

1. 先完全退出 Bili-Listen。
2. 在本仓库 Releases 的 Windows Preview 下载 `BiliListen.Windows.exe`；也可以从 **Actions → Windows preview → 最新成功运行**下载同名 artifact。
3. 把它复制到首次安装时解压的完整程序文件夹，确认覆盖旧 EXE；不要单独运行更新包里的 EXE。其他运行文件和 B 站登录数据都会保留。

Windows 试用版的限制和详细操作见 [Windows 试用说明](docs/WINDOWS-PREVIEW.md)。遇到问题时，请提供错误弹窗文字或 Windows「可靠性监视器」中的崩溃信息，并说明下载的是完整安装包还是 EXE 更新包。

## 从源码构建（给开发者）

### macOS

macOS 客户端需要 macOS、Xcode 命令行工具、git 和 cmake：

```bash
xcode-select --install          # 安装命令行工具（已安装会提示）
brew install cmake              # 或者用 cmake.org 的安装包
git clone https://github.com/YihangQiu/Bili-Listen.git
cd Bili-Listen
./build.sh --install            # 构建并安装到 /Applications
```

第一次构建会自动下载 whisper.cpp（v1.7.6）的源码并编译语音识别引擎，需要几分钟。访问 GitHub 比较慢的话，可以指定镜像：

```bash
WHISPER_REPO=<whisper.cpp 的镜像地址> ./build.sh --install
```

架构说明、测试命令和注意事项见 [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md)。

### Windows

构建需要 Windows x64 和 .NET 10 SDK；运行应用还需要 Microsoft Edge WebView2 Runtime。安装 .NET 10 SDK 后，在 PowerShell 中克隆仓库并进入项目目录：

```powershell
git clone https://github.com/YihangQiu/Bili-Listen.git
cd Bili-Listen
```

运行歌词匹配测试：

```powershell
dotnet run --project windows/BiliListen.Windows.Tests/BiliListen.Windows.Tests.csproj --configuration Release
```

在开发环境直接运行：

```powershell
dotnet run --project windows/BiliListen.Windows/BiliListen.Windows.csproj
```

发布独立的 Windows x64 程序：

```powershell
dotnet publish windows/BiliListen.Windows/BiliListen.Windows.csproj `
  --configuration Release `
  --runtime win-x64 `
  --self-contained true `
  -p:PublishSingleFile=true `
  --output publish
```

发布目录里除 EXE 外还包含运行所需的 WebView2/WPF 文件；分发或运行时请保留整个目录。Windows 版的试用功能和已知限制见 [Windows 试用说明](docs/WINDOWS-PREVIEW.md)。

## 参与完善

这个项目是为了"边办公边听 B 站"而开发的，目前 macOS 版已在 Apple 芯片 Mac 上测试，Windows x64 版仍处于试用阶段。欢迎提 Issue 和 Pull Request，例如：

- 改进 Windows 试用版，支持更多 Windows 环境
- 适配 Linux 和 Intel 芯片的 Mac
- 让字幕生成更快、更细（现在按 5 分钟一段，跳到新位置要等约 1 分钟）
- 提高中英文语音识别的准确率，尤其是唱歌和专有名词
- 接入更多字幕来源、更好的字幕匹配
- 界面和多显示器、全屏应用下的表现
- 使用说明和文档的改进

## 版权、隐私与致谢

- 代码以 [MIT 许可证](LICENSE) 开源，仅供个人学习与使用。
- 歌曲字幕（歌词）来自网易云音乐、QQ 音乐、LRCLIB，版权归各自的权利人所有；「哔哩哔哩」「bilibili」是其权利人的商标。本项目与这些公司没有任何隶属关系，请勿用于商业用途。
- 语音识别使用 [whisper.cpp](https://github.com/ggml-org/whisper.cpp)（MIT 许可）和 OpenAI 的 Whisper 模型（MIT 许可），完全在本机运行。
