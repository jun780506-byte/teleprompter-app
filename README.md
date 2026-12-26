# 提词器 Pro（原生 iOS App，v2.0）

SwiftUI 原生 iOS 提词器，对标芦笋提词器核心体验。**全部免费、无会员、无内购、无第三方 SDK、不联网上传稿件。**

- Bundle ID：`com.liu.teleprompter`（不变）
- 部署目标：iOS 17.0
- 工程文件：`TeleprompterApp.xcodeproj`（单 Target「提词器」）
- 云端编译：`.github/workflows/build-ipa.yml`（GitHub Actions，macOS 机器，产出未签名 IPA）

## 它能做什么

| 功能 | 怎么做 |
|---|---|
| **悬浮到原相机（画中画）** | 用 iOS 15+ 的 `AVPictureInPictureController` + `AVSampleBufferDisplayLayer`，把提词文字逐帧渲染成 1280×720 BGRA `CMSampleBuffer`（约 15fps，CoreGraphics/CoreText 绘制）喂给系统画中画。悬浮窗可拖动、可缩放，盖在苹果「相机」等任何 App 上，**不会录进视频**。文字纯白、当前字珊瑚色底块、已读字变暗、上一句/下一句窗口、支持镜像、字号/行距/边距/背景可调 |
| 智能跟读（默认） | `SFSpeechRecognizer` zh-CN 持续识别（45 秒轮换），Run 57 刹车逻辑原样保留：**停就停、不超前、对上 2 个字就跟**。读到哪滚到哪，当前字高亮；长稿后半段不衰减；识别失效自动回落匀速，麦克风恢复后自动重启跟读 |
| 匀速滚动 | 90～270 字/分，按字线性推进，平滑连续滚动 |
| 提词页 | 全屏看词：字号/行距/字距/文字颜色/当前行位置/已读变暗/文字镜像可调，双指捏合缩放字号，拖动手动滚动 + 惯性，松手后跟读从新位置继续；轻点隐藏按钮，双击暂停（设置可关）；蓝牙键盘空格暂停、方向键切句 |
| App 内拍摄 | 全屏美颜预览（CoreImage 轻磨皮 + 提亮，不夸张）、提词窗可拖动/双指缩放、提词窗背景不透明度、点按对焦 + 曝光滑杆、前后摄、1080p/4K、倒计时 0/3/5/10 秒、录制计时、成片自动存相册且不含提词 |
| 台词库 | 新建/编辑/删除/复制、星标收藏、只看收藏、搜索、排序（最近编辑/创建时间/标题/字数）、字数与预计时长；导入 txt / md / docx / doc / rtf（尽力）或从剪贴板粘贴；内置五类行业模板（口播带货/探店/知识分享/演讲发言/直播开场） |
| 编辑页 | 标题 + 正文、实时字数/句数/预计时长、目录跳段（按段落）、`**加粗**` 标记、行首 `#` 标题段、套用模板 |
| 设置 | 跟读灵敏度、双击暂停、默认字号/行距/速度、悬浮窗参数、拍摄默认值、图文教程、一键复制诊断信息 |

## 悬浮到原相机怎么用

1. 首页点一篇稿件 → 面板里选 **「悬浮到原相机」**（或进入提词页后点右上角同名按钮）
2. 首次会请求 **麦克风** 与 **语音识别** 权限，请都允许
3. 屏幕出现悬浮提词小窗（画中画）。拖动换位置，双指捏合放大缩小
4. 回到桌面，打开苹果 **「相机」** App → 视频 → 录制。提词小窗一直盖在画面上，录出来的视频里没有提词
5. 念稿即可：智能跟读模式读到哪滚到哪、停就停
6. 录完回到本 App，点 **「停止悬浮」**（悬浮卡上或首页顶部横幅）

悬浮期间 App 内会一直显示一张「悬浮提词中」小卡，点它可以回到提词页，上面有「停止悬浮」。

## 先说清楚的限制（别被误导）

1. **悬浮窗的大小、形状、位置由系统画中画决定**，App 只能决定里面显示什么（字号、行距、边距、背景）。iOS 画中画在「设置 › 通用 › 画中画」里关闭后无法启动，App 会给出中文提示和重试按钮。
2. **原相机模式没有美颜。** 美颜只在 App 内拍摄生效；原相机模式用苹果相机自己的效果，界面上已明确标注，不假装。
3. **后台持续跟读依赖 `UIBackgroundModes = audio`。** 原相机录制视频时会独占麦克风，本 App 的音频会话被系统中断，跟读自动切为匀速滚动（速度取最近测得的语速）；相机录完释放麦克风后自动恢复跟读。这是 iOS 的麦克风独占机制，任何提词 App 都绕不开。
4. **画中画背景透明“尽力而为”**：像素缓冲带 alpha，但系统悬浮窗是否尊重 alpha 由系统决定；不保证真正透明。
5. **中文语音识别需要联网或已下载中文语音模型**（iOS 系统限制），不可用时自动回落匀速。
6. **App 内拍摄为竖屏录制**（页面锁定竖屏，保证成片方向正确）。横屏拍摄请用「悬浮到原相机」。
7. **音量键遥控未实现**：公开 API 不允许 App 拦截音量键而不改系统音量；蓝牙键盘/遥控器的方向键与空格已支持（尽力）。
8. 不做：会员/内购、云同步账号、AI 写稿、剪口播剪辑。

## 工程结构

```
TeleprompterApp/
  TeleprompterAppApp.swift     入口 + AppDelegate（拍摄页竖屏锁定）
  Info.plist                   权限中文说明（相机/麦克风/语音识别/相册）+ UIBackgroundModes audio + 横竖屏
  Models/
    Script.swift               稿件模型（收藏/分类/创建时间、旧数据兼容）、正文解析（去 ** # 标记、按句切分）、仓库
    AppSettings.swift          全局设置（UserDefaults 持久化）
    ScriptTemplates.swift      内置五类行业台词模板
    ScriptImporter.swift       txt/md/docx/doc/rtf 导入 + 剪贴板粘贴导入
    PrompterSession.swift      App 级会话：持有提词引擎，贯穿首页/提词页/悬浮窗
  Speech/
    SpeechFollowManager.swift  跟读门面（原样保留，新增 displayPosition / 灵敏度 / 线路变化恢复）
    SpeechRecognitionManager.swift  识别任务生命周期（原样保留，新增 rebuildAudioEngine）
    ScriptAligner.swift        滑动窗口对齐 + 2 字就跟（未动）
    TeleprompterTracker.swift  确认队列 + 直通快车道 + 刹车（未动）
    SpeechRateEstimator.swift / TextNormalizer.swift（忽略字符新增 * #）
    PrompterEngine.swift       提词引擎：统一驱动跟读/匀速、失效回落、中断恢复、推送悬浮窗状态
    UniformScrollEngine.swift  匀速滚动引擎
    AudioSessionController.swift  playAndRecord + voiceChat 音频会话、中断/线路变化监听
  PiP/
    PiPTeleprompter.swift      画中画控制器 + 悬浮卡 + 15fps 渲染循环 + 中文错误与重试
    PiPTextViewRenderer.swift  CoreText 逐帧绘制到 BGRA 像素缓冲
  Camera/
    CameraManager.swift        相机采集 + 美颜帧处理 + AVAssetWriter 录像 + 对焦/曝光
    BeautyFilter.swift / BeautyPreviewView.swift
  Views/
    ContentView.swift          首页台词库（搜索/排序/收藏/导入/模板/删除确认）
    ScriptActionSheet.swift    稿件操作面板（提词/拍摄/悬浮/编辑/复制/收藏/删除）+ 模板选择页
    EditorView.swift           编辑页（目录跳段、加粗标记、套用模板）
    TeleprompterView.swift     提词页 + 悬浮引导动画 + 悬浮横幅 + 提词设置面板
    PrompterTextView.swift     UITextView/TextKit1 提词文本视图（平滑滚动、逐字底块、已读变暗、手动拖动）
    RecorderView.swift         拍摄页（提词窗可拖动缩放、对焦曝光、倒计时、美颜/显示/拍摄面板）
    SettingsView.swift         设置页 + 图文教程
    SpeechDiagnosticsBar.swift 诊断栏 + 诊断信息文本
    SharedComponents.swift     通用组件（大按钮/滑杆/开关/选择器/提示条/进度条）
    TeleprompterTheme.swift    深色摄影棚视觉系统
    OrientationLock.swift      拍摄页竖屏锁定
```

## 构建方式

### 方式一：GitHub Actions 云端编译未签名 IPA（推荐，无需 Mac）

1. 把整个文件夹推到 GitHub 仓库（`main` 或 `master` 分支），或在仓库 Actions 页手动点 **Build unsigned IPA**
2. 跑完后下载产物 `TeleprompterApp-unsigned-ipa`（里面是 `TeleprompterApp-unsigned.ipa`）
3. 用 Zeus / SideStore / Sideloadly 等以你自己的 Apple ID 签名安装（免费 Apple ID 7 天需续签，Bundle ID 被占用就改一个后缀）

### 方式二：Mac 上用 Xcode 编译

1. Xcode 16 打开 `TeleprompterApp.xcodeproj`，选自己的 Team
2. 真机选你的 iPhone，点运行（第一次要在 设置 › 通用 › VPN 与设备管理 里信任开发者证书）
3. 首次打开请允许：相机、麦克风、语音识别、相册

### 权限说明（Info.plist 已写好中文说明）

- `NSCameraUsageDescription`：App 内录制与美颜预览
- `NSMicrophoneUsageDescription`：录视频声音、语音识别跟读、悬浮到原相机时后台跟读
- `NSSpeechRecognitionUsageDescription`：智能跟读
- `NSPhotoLibraryAddUsageDescription`：保存成片到相册
- `UIBackgroundModes: audio`：悬浮到原相机时后台持续跟读与喂帧

## 真机验证清单（没经过真机测试就不算修好）

**悬浮提词（最重要）**
- [ ] 点「悬浮到原相机」后悬浮窗出现，可拖动、可缩放；App 退到后台、切到「相机」后悬浮窗不消失
- [ ] 原相机录制出来的视频里没有提词文字
- [ ] 跟读模式：念稿时悬浮窗逐字高亮、停就停、不超前；切到相机录制时自动变匀速，录完自动恢复跟读
- [ ] 系统画中画关闭 / 其他 App 正在画中画时，App 给出中文提示，点「重试」可恢复
- [ ] 悬浮卡上的「停止悬浮」、悬浮窗上的关闭按钮、首页横幅的「回到提词」都正常
- [ ] 悬浮窗字号/背景/行距/边距/镜像设置实时生效

**智能跟读**
- [ ] 慢速逐字读逐字亮；正常/快速读不超前；停顿 3～5 秒停住不提前亮下一句
- [ ] 3～5 分钟长稿后半段仍灵敏；45 秒轮换无感
- [ ] 拔插外部麦克风、蓝牙麦断开后自动恢复；语音权限关闭时自动回落匀速

**提词页**
- [ ] 字号/行距/字距/颜色/当前行位置实时生效；双指捏合缩放；拖动后跟读从新位置继续
- [ ] 轻点隐藏按钮、双击暂停、蓝牙键盘空格/方向键可用

**App 内拍摄**
- [ ] 全屏预览无黑边；美颜自然、关掉即原画；镜像所见即所得；1080p/4K 成片无提词
- [ ] 提词窗拖动/缩放顺手；点按对焦框出现、曝光滑杆可用；倒计时 0/3/5/10 秒
- [ ] 录完自动保存到相册；进入拍摄页自动竖屏、退出恢复

**台词库与设置**
- [ ] 新建/编辑/删除/复制/收藏/搜索/排序正常；旧版本稿件自动迁移
- [ ] 导入 txt（含 GBK）、docx 成功；粘贴导入成功；五类模板可套用
- [ ] 编辑页目录跳段、加粗标记生效；设置项改动后重启 App 仍保留

## 版本

- v2.0 — 2026-12-27：专业版。新增悬浮到原相机（画中画）、统一提词引擎（跟读/匀速/回落/中断恢复）、全新提词页与拍摄页、台词库（收藏/搜索/排序/导入/模板）、编辑页目录跳段、设置页与教程。详见 `CHANGES.md`、`DONE.md`。
- v1.0 — 2026-12-09：原生 App 工程 + 智能跟读 + 美颜。
