# 开发文档

面向想读懂代码、参与开发的同学。只想使用软件的话看 [README](../README.md) 就够了。

## 一、它是怎么工作的

### 为什么是"自带浏览器窗口"

macOS 15.4 起，第三方应用读取系统"正在播放"信息（MediaRemote）会被拒绝，
所以没法知道 Chrome / Safari 里在放什么，只能在应用自己的 WKWebView 里播放。
注入脚本 `BridgeScript.swift` 每 250 ms 上报一次 `<video>` 的播放状态。

### 数据流

```
WKWebView（B 站页面）
  └─ BridgeScript：上报 <video> 状态 ──► PlaybackState
                                              │
                       LyricsCoordinator ─────┘ 决定"换歌了/暂停了/拖动了"
                                              │
                       LyricsResolver：判断是什么内容 ──► ResolveOutcome（歌词 + 备注）
                                              │
                       Lyric：带时间的歌词行 ──► LyricsView / LyricsPanel：悬浮显示、逐字高亮
```

### 内容怎么分流（`Resolver.swift`）

| 视频类型 | 判断依据 | 做法 |
| --- | --- | --- |
| 单首歌（含分 P 的歌曲合集） | 标题 / 分P 名能解析出歌名歌手 | 网易云 / QQ 音乐 / LRCLIB 搜索打分（时长 45% + 歌名 35% + 歌手 20%） |
| 一个视频里很多首歌 | 标题里列了歌单（`TrackQuery.songList`） | 歌单逐首查歌词 → 本机识别整段 → `CollectionAligner` 用文字相似度找出每首歌在视频里的位置 |
| 讲解、访谈等 | `TrackQuery.isTalk`（科普/讲解类关键词）或非音乐分区 | 本机识别生成字幕；B 站字幕逐 30 秒段核对，对得上的段落才采用 |
| 纯音乐 / 伴奏 | 候选歌词标记为 instrumental | 不显示 |

B 站接口的 `tname` 经常是空的，音乐分区只能靠 `tid` 判断（`BiliAPI.swift`）。

### 语音识别链路（`TranscriptService.swift`、`Transcriber.swift`）

取音频流地址 → 带 `Range` 头下载整段音频 → 解码成 16 kHz 单声道 → 按 **5 分钟一段**切块 →
每段用 whisper.cpp（Metal 加速）按 30 秒窗口识别 → 清洗（去幻觉、修标点）→ 结果按段缓存。

- 识别顺序按"离播放位置最近的未完成段优先"排；拖动进度会更新优先级。
- **结果按段（5 分钟）整体输出**，所以第一次看或跳到没识别过的位置，要等一段识别完（Apple M4 上约 45–75 秒）字幕才出现。
- 缓存在 `~/Library/Caches/BiliLyrics/asr/`，模型在 `~/Library/Application Support/BiliLyrics/models/`。

### B 站字幕为什么不能直接用

`x/player/v2` 的 AI 字幕（`ai-zh`）不稳定：同一个视频多次请求可能返回不同内容，有时甚至是别的视频的字幕；
中文讲解几乎为空，英文访谈却翻译得很好。所以 `mergeVerifiedSubtitles` 以本机识别为基准，
逐 30 秒段统计字数和相似度，"对得上"的段落才采用 B 站字幕，其余用本机识别。

### 直连 B 站（`DirectRelay.swift`）

开着代理软件（Clash 等）时，B 站会拦截从代理出口发出的请求。软件自己的请求好办：
URLSession 的 `connectionProxyDictionary = [:]` 即可绕过系统代理。但 WKWebView 只有"指定代理"的接口，
没有"不走代理"的选项，而且 macOS 15 上 Network.framework 的连接也会自动走系统代理。
所以做法是：在进程内起一个只监听 127.0.0.1 的 HTTP CONNECT 中转，用普通套接字直连目标网站，
再让网页把这个中转当成代理。

几个必须知道的限制：

- 网页组件一旦被指定了代理，运行中**改不回**"使用系统代理"（设成空数组也不行）。所以"取消直连"要重启软件。
- 改完代理后网页组件会继续复用旧连接。所以打开直连时要先结束它的网络进程（`_terminateNetworkProcess`，私有接口，调用前判断 `responds(to:)`），再重新加载页面；网络进程重启需要时间，加载不出来会自动重试。

## 二、目录结构

```
src/
  main.swift                  入口：判断是不是命令行模式，否则启动 AppKit
  AppDelegate.swift           菜单栏图标、菜单、各动作、使用帮助（显示的就是 resources/Help.txt 的内容）
  BrowserWindowController.swift  内置浏览器窗口（WKWebView）和导航处理
  BridgeScript.swift          注入 B 站页面的脚本
  LyricsCoordinator.swift     播放状态 → 歌词匹配 → 桌面面板
  Resolver.swift              决策入口；歌词源搜索打分；字幕核对合并；LyricsStore 缓存
  Providers.swift             网易云 / QQ 音乐 / LRCLIB
  TitleParser.swift           从标题推断歌名、歌手、歌单、是否讲解类
  Transcriber.swift           whisper 封装（WhisperEngine）、音频解码、模型下载
  TranscriptService.swift     取音频 → 解码 → 分段识别 → 清洗 → 缓存
  CollectionAligner.swift     歌单对位（文字相似度投票 → 每首歌的位置）
  Lyric.swift                 歌词数据结构和 LRC 解析
  LyricsPanel.swift           悬浮歌词面板（逐字高亮、描边、配色）
  ColorMenu.swift             「字幕颜色」菜单
  DirectRelay.swift           直连中转
  Settings.swift              持久化设置
  ToolCommands.swift          命令行自测和调试命令
  SelfTest.swift              数据链路自测
  TestHooks.swift             界面自动化测试钩子
  AppLog.swift / HTTP.swift / JSON.swift / BiliAPI.swift / SearchWindowController.swift
include/BiliLyrics-Bridging-Header.h   调用 whisper.cpp C 接口用的桥接头文件
resources/                    图标、应用内使用说明（Help.txt）
tools/                        生成图标、OCR 校验、列出窗口位置用的小工具
test/analyze_ocr.py           分析 OCR 同步校验的报告
build.sh                      构建脚本
docs/                         本文档、README 配图、每个版本的更新说明
```

## 三、构建

软件叫「B站桌面字幕」，仓库叫 Bili Listen。包名 `cn.yhqiu.bililyrics`、可执行文件名 `BiliLyrics`、
数据目录名是**内部标识**，和对外名字不同，也不要改：一改，用户已安装版本的设置、登录状态和缓存就对不上。

```bash
xcode-select --install      # Command Line Tools 就够，不需要完整的 Xcode
brew install cmake
./build.sh                  # 产物：build/BiliLyrics.app
./build.sh --install        # 构建并安装到 /Applications/B站桌面字幕.app
```

`build.sh` 做的事：

1. 检查 `xcrun`、`swiftc`、`git`、`cmake`。cmake 的查找顺序：`CMAKE` 环境变量 → `PATH` 里的 → `toolchain/` 下的便携版。
2. `third_party/whisper.cpp` 不存在就 `git clone --depth 1 --branch v1.7.6`（默认地址 `https://github.com/ggml-org/whisper.cpp`，可用 `WHISPER_REPO` 换成镜像）。这个目录不在仓库里。
3. 第一次会编译 whisper.cpp 的静态库：`GGML_METAL_EMBED_LIBRARY=ON` 把着色器源码内嵌、运行时再编译，所以不需要 `xcrun metal`。
4. `swiftc -O -target arm64-apple-macosx13.0` 一次编译 `src/*.swift`，链接 whisper 静态库。
5. 写 Info.plist，ad-hoc 自签名（没有开发者证书，所以没有公证，用户第一次打开要在系统设置里放行）。

开发构建的目录名是 `build/BiliLyrics.app`，`zh_CN.lproj/InfoPlist.strings` 让它在中文系统里显示为「B站桌面字幕」；
发布包和安装后的目录名直接就是 `B站桌面字幕.app`（Finder 只认目录名）。

只有 Apple 芯片（arm64）的构建。whisper.cpp 在 Intel 上只能走 CPU，没有试过。

## 四、测试

```bash
./build.sh
APP=build/BiliLyrics.app/Contents/MacOS/BiliLyrics

# 数据链路自测
$APP --selftest --offline   # 只跑不联网的部分（CI 用这个：构建机在海外，访问 B 站和歌词网站不稳定）
$APP --selftest --quick     # 加上 B 站接口和三个歌词源，跳过耗时的完整匹配
$APP --selftest             # 全部

# 界面测试（真实播放 B 站视频，报告 JSON；`--png` 额外把歌词面板渲染成图片）
$APP --uitest --open "https://www.bilibili.com/video/BV1mwHae7ELQ/?p=1" --autoplay --volume 0.02 \
     --exit-after 60 --report /tmp/r.json --png /tmp/lyrics.png
```

### `--uitest` 常用参数

| 参数 | 作用 |
| --- | --- |
| `--open <网址>` | 打开哪个页面（不带则打开 B 站首页，用来测"启动首页被拦截"的问题） |
| `--autoplay` | 页面加载后自动点播放 |
| `--volume 0.02` | 把视频音量调低 |
| `--seek 秒` / `--seek-any` | 跳到某个时间点；`--seek-any` 允许往回跳 |
| `--exit-after 秒` | 多少秒后退出 |
| `--report 文件` / `--png 文件` | 报告和歌词面板截图 |
| `--ui-test` | 字号、锁定、显示/隐藏等界面项（会改设置，测完自动恢复） |
| `--color-test` | 字幕颜色：预设 → 自定义 → 调色盘 → 恢复默认 |
| `--search-test` | 手动搜索歌词并选择，再恢复自动匹配 |
| `--direct-test` | 模拟在菜单里打开「直连 B 站」，再取消；报告 `ui.direct*` 各项 |
| `--relaunch-test` | 测试"重启软件并回到当前页面" |
| `--ocr-test` / `--frames 目录` / `--activate-for-frames` | 截视频帧做 OCR，校验歌词同步（之后跑 `python3 test/analyze_ocr.py 报告`） |

报告里值得看的字段：`pageChecks[].blocked`（应为 false）、`events`（导航、自动播放、跳转）、`textLog`（歌词面板上出现过的每一句）、`log`（运行日志，排查"为什么没出字幕"）。

测试注意：

- 连续多次自动加载同一个 B 站页面会触发风控（"出错啦"页），测试之间留出间隔；网易云连续搜索会回 405「操作频繁」。
- 界面测试会读写字号、锁定、可见性、颜色等设置（`--ui-test`、`--color-test` 结束时会恢复）。
- 本机 Bash 没有"屏幕录制"权限时：`screencapture` 只能拍到壁纸。界面验证靠 `--png` 自渲染；窗口是否真的出现在屏幕上可以用 `tools/list_windows.swift` 查（不需要权限）。
- 播放窗口被全屏应用挡住时页面是 `visibilityState=hidden`，截帧全黑，OCR 校验做不了。

## 五、调试命令和环境变量

都在 `ToolCommands.swift` 里，直接 `await` 执行，不启动界面：

| 命令 | 用途 |
| --- | --- |
| `--resolve BV 分P` | 打印候选歌词的打分 |
| `--resolve2 BV [分P]` | 跑和软件里一样的完整匹配流程（每次都用空的缓存） |
| `--collection BV [--no-cache]` | 合集视频：歌单 → 歌词库 → 对位，逐首打印偏移和置信度 |
| `--subs BV cid [秒数] [--sing]` | 列出某视频的字幕轨道和有效行数，每条轨道存成 `cc_<语言>.json` |
| `--merge BV cid cc.json [秒数]` | 用缓存的本机识别结果 + 一份 B 站字幕，看"核对合并"每一段的判定 |
| `--asr-bvid BV cid 秒数 是否唱歌` | 对某个视频做完整转写（秒数 > 0 表示只识别前一段且不读写缓存） |
| `--asr 音频 模型 [最多秒数] [是否唱歌] [起始秒]` | 直接识别一个本地音频文件 |
| `--audio-urls BV cid` | 把音频流候选地址写到输出目录的 `urls.txt` |
| `--dl 网址 目标文件` | 测试带进度的下载 |

中间文件写到系统临时目录下的 `bili-listen-debug/`（命令会打印路径）。

| 环境变量 | 作用 |
| --- | --- |
| `BL_DIRECT=1` | 强制打开直连（不写入设置） |
| `BL_MODELS_DIR=目录` | 换一个模型目录（比如指到空目录，测"还没有下载模型"的情况） |
| `BL_RETRY_PHASES=0,5,10` | 合集对位时换相位重识别的相位列表 |
| `BL_CC` / `BL_CCFILE` | 调试合集对位 / 字幕核对时，用一份 B 站字幕文件代替识别结果 |
| `BL_FROM=秒` | `--subs` 从第几秒开始打印样例 |
| `BL_LANG` / `BL_FA` / `BL_NST` / `BL_NOCTX` / `BL_NSPCH` / `BL_LOGLP` | whisper 参数：识别语言、Flash Attention、抑制"谢谢观看"类幻觉、是否带上文、无语音阈值、对数概率阈值 |

## 六、需要注意的坑

**入口与主线程**

- `main.swift` 顶层出现 `await` 后，main 就是异步入口。**启动界面之前不能真的 `await` 任何东西**，哪怕是一个立刻返回的函数：
  主线程后面的派发任务会停止投递，定时器照走，但 WKWebView 的加载回调再也收不到（窗口正常显示，网页空白）。
  所以命令行模式要先用同步函数 `ToolCommands.isRequested` 判断，是才去 `await`。
- 命令行入口也必须直接 `await`，不能用 `Task + semaphore.wait()`：主线程被堵住，而任务恰好要排到主线程上，永远死锁。

**B 站**

- `api.bilibili.com` 对不带 buvid3 Cookie 的请求返回 412，先调 `x/frontend/finger/spi` 拿 buvid。
- 音频 CDN 只接受带 `Range` 头的请求，不带就 403；同一个文件短时间反复请求会被限流（567）。
- 共享出口 IP（校园网、公司网络）不带 Cookie 访问视频页容易被风控；代理的境外出口更明显。
- WKWebView 默认 UA 没有 `Version/x Safari/y`，B 站首页会跳"浏览器版本过低"；已设成本机 Safari 的完整身份。视频页不会跳，所以一定要测"启动首页"这条路径。
- AI 字幕不可信，见上文。

**whisper**

- `no_context` 默认会把上一窗口的文字当作下一窗口的提示，唱歌时的幻觉会一路传染甚至吞掉整首歌，已关掉。
- 分窗边界落在间奏上会整窗胡说，靠换相位再识别一遍、结果合并补救。
- 每段第一句的起始时间常偏早：一句话只有几个字却横跨十几秒的，按每字 0.5 秒从结束时间往回推。
- 唱歌的歌词文件开头常混着制作名单，按关键词、人名列表、行间距过滤。

**系统网络接口**

- macOS 15 上 Network.framework 的连接（`NWConnection`，不管用域名还是 IP）和 URLSession 一样会自动走系统代理。
- `getaddrinfo(host, nil, …)` 解析出来的地址端口是 0，要自己填。
- macOS 上 `accept` 出来的套接字会继承监听套接字的 `O_NONBLOCK`。
- 给已关闭的套接字 `send` 会触发 SIGPIPE，套接字要设 `SO_NOSIGPIPE`。

**其它**

- 小心用字符串区间替换改代码：锚点不唯一时会误删一大段。改动前先确认锚点唯一。
- 改动 `src/` 后除了跑自测，一定要跑一次界面测试：命令行自测覆盖不到"网页能不能加载"。
- 界面上给用户看的文字（面板提示、菜单、对话框、使用说明、README）一律说"字幕"，不写"歌词"：软件的定位是字幕，听歌时显示的歌词也是字幕。只有一处例外：版权声明里的"歌曲字幕（歌词）来自……"。代码里的 `Lyric` / `lyrics` / `LyricsResolver` 是内部命名，不用改。

## 七、发布

对外按"发布会原则"呈现，只展示现在的样子：README 和应用内使用说明只写当前的情况，
不写"原来叫什么"之类的开发过程（用户不需要知道这些）；版本说明介绍这个版本有什么。
提交历史和旧版本按正常方式保留。

1. 改 `build.sh` 里的 `VERSION`，在 `docs/release-notes/` 写一份 `<标签>.md`。
2. 提交并打标签：`git tag v1.2.3 && git push origin main --tags`。
3. GitHub Actions（`.github/workflows/build.yml`）会在 macOS（Apple 芯片）的构建机上构建、跑离线自测、打包成
   `Bili-Listen-<标签>-macOS-Apple-Silicon.zip`，并自动创建 Release。
   平时推送到 `main` 或提 PR 只构建和自测，不发布。

本机没有 `gh` 的时候，可以用 GitHub 的公开 API 查看构建状态和 Release：
`https://api.github.com/repos/YihangQiu/Bili-Listen/actions/runs`、`https://api.github.com/repos/YihangQiu/Bili-Listen/releases`。
公开 API 不登录时每个 IP 每小时只能查 60 次，查得太勤会被限流（返回 403），等一小时或换个出口再查。

GitHub 的 macOS（Apple 芯片）构建机有时很紧张：任务排队太久会被 GitHub 自动取消，
提示 `The job was not acquired by Runner of type hosted even after multiple attempts`。这不是代码问题，
在仓库的 Actions 页面点「Re-run jobs」重跑即可；推送标签触发的发布构建如果被这样取消，重新跑一次就会补上 Release。

## 八、已知限制，欢迎改进

- 只有 Apple 芯片的 macOS 版本；只在 macOS 15 上测试过。
- 字幕按 5 分钟一段整体输出，跳到没识别过的位置要等约 1 分钟。改成像 30 秒窗口那样边识别边输出，体验会好很多。
- 唱歌和专有名词的识别准确率有限。
- 「取消直连」需要重启软件（网页组件的限制，见上文）。
- 读取不到系统"正在播放"信息，只能在自带的窗口里播放。
