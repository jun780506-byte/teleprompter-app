# DONE — 提词器 Pro v2.0（Run 58）

日期：2026-12-27 · Bundle ID `com.liu.teleprompter` 不变 · iOS 17.0 · 无第三方 SDK · 无内购

## 一句话总结

在 Run 57 基础上升级为专业版：**新增「悬浮到原相机」画中画提词**（`AVPictureInPictureController` + `AVSampleBufferDisplayLayer`，CoreText 逐帧渲染 BGRA，15fps，后台持续），并补齐台词库（收藏/搜索/排序/导入/模板）、编辑页目录跳段、全新提词页与拍摄页（可拖动缩放提词窗、对焦曝光）、设置页与图文教程。跟读对齐核心 `TeleprompterTracker.swift`、`ScriptAligner.swift` 未改动（停就停、不超前、2 字就跟）。

## 改了哪些文件

### 新增（16 个，已注册进 `TeleprompterApp.xcodeproj/project.pbxproj` 的 PBXBuildFile / PBXFileReference / PBXGroup / Sources）

| 文件 | 作用 |
|---|---|
| `TeleprompterApp/PiP/PiPTeleprompter.swift` | 画中画控制器、悬浮卡（承载 displayLayer + 停止悬浮按钮）、15fps 渲染循环、playbackDelegate、中文错误与重试 |
| `TeleprompterApp/PiP/PiPTextViewRenderer.swift` | `PiPDisplayConfig` / `PiPTextState`，CoreText 绘制上一句/当前句/下一句，当前字底块、已读变暗、镜像 |
| `TeleprompterApp/Speech/PrompterEngine.swift` | 统一提词引擎：跟读 / 匀速 / 失效回落 / 中断恢复 / 推送悬浮窗状态；`ScriptDocument.globalPosition` 扩展 |
| `TeleprompterApp/Speech/UniformScrollEngine.swift` | 匀速滚动（90~270 字/分） |
| `TeleprompterApp/Speech/AudioSessionController.swift` | playAndRecord + voiceChat 音频会话；中断 / 线路变化监听 |
| `TeleprompterApp/Models/AppSettings.swift` | 全局设置持久化（`PromptTextColor` 默认纯白） |
| `TeleprompterApp/Models/PrompterSession.swift` | App 级会话（引擎随 App 存活，悬浮期间离开页面不断流） |
| `TeleprompterApp/Models/ScriptTemplates.swift` | 五类行业模板 |
| `TeleprompterApp/Models/ScriptImporter.swift` | txt/md/docx/doc/rtf 导入、剪贴板导入 |
| `TeleprompterApp/Views/PrompterTextView.swift` | UITextView + TextKit 1 提词文本视图（平滑滚动、逐字底块、已读变暗、拖动、捏合） |
| `TeleprompterApp/Views/TeleprompterView.swift` | 提词页、悬浮引导动画、悬浮中横幅、提词设置面板 |
| `TeleprompterApp/Views/ScriptActionSheet.swift` | 稿件操作底部面板、模板选择页 |
| `TeleprompterApp/Views/SettingsView.swift` | 设置页、图文教程、复制诊断 |
| `TeleprompterApp/Views/SharedComponents.swift` | 通用组件（大按钮/滑杆/开关/选择器/提示条/进度条） |
| `TeleprompterApp/Views/SpeechDiagnosticsBar.swift` | 诊断栏、诊断信息文本 |
| `TeleprompterApp/Views/OrientationLock.swift` | 拍摄页竖屏锁定 |

### 修改

| 文件 | 改动 |
|---|---|
| `TeleprompterApp/Models/Script.swift` | `Script` 加 `createdAt/isFavorite/category` + 旧数据兼容解码；`ScriptParser` 去 `**`/`#` 标记、按句切分保留标点、长句拆短；仓库加复制/收藏/搜索/排序 |
| `TeleprompterApp/Speech/SpeechFollowManager.swift` | 加 `sensitivity`（只缩放断流重建/宽扫描等待）、`displayPosition`、`handleAudioRouteChange()`；刹车逻辑未动 |
| `TeleprompterApp/Speech/SpeechRecognitionManager.swift` | 加 `rebuildAudioEngine()`；`start()` 前先收掉旧识别任务（手动拖动/跳句反复重启不残留） |
| `TeleprompterApp/Speech/TextNormalizer.swift` | 忽略字符加 `*` `#` |
| `TeleprompterApp/Camera/CameraManager.swift` | 隐藏预览层做坐标换算；`focus(at:inPreviewSize:)`、`setExposureBias(_:)`、`currentExposureBias` |
| `TeleprompterApp/Views/RecorderView.swift` | 重写：全屏美颜预览 + 对焦/曝光 + 可拖动缩放提词窗 + 顶栏/控制坞/三面板 + 倒计时 0/3/5/10 |
| `TeleprompterApp/Views/ContentView.swift` | 重写为台词库 |
| `TeleprompterApp/Views/EditorView.swift` | 重写：目录跳段、加粗标记、套用模板、实时统计 |
| `TeleprompterApp/Views/TeleprompterTheme.swift` | 加悬浮功能色 `sky` 系列 |
| `TeleprompterApp/TeleprompterAppApp.swift` | AppDelegate（竖屏锁定）+ 注入 `AppSettings`/`PrompterSession` |
| `TeleprompterApp/Info.plist` | `UIBackgroundModes audio`、横竖屏方向、`UILaunchScreen`、权限说明更新、版本 2.0(2) |
| `TeleprompterApp.xcodeproj/project.pbxproj` | 注册 16 个新文件、新增 PiP 分组、版本号 2.0/2 |
| `TeleprompterApp.xcodeproj/xcshareddata/xcschemes/提词器.xcscheme` | 新增共享 Scheme，保证 GitHub Actions `-scheme "提词器"` 在干净机器上可解析 |
| `README.md` / `CHANGES.md` | 用法、限制、真机验证清单、改动说明 |

### 未动

`Speech/ScriptAligner.swift`、`Speech/TeleprompterTracker.swift`、`Speech/SpeechRateEstimator.swift`、`Camera/BeautyFilter.swift`、`Camera/BeautyPreviewView.swift`、`.github/workflows/build-ipa.yml`、`Assets.xcassets`。

## 新增功能

1. **悬浮到原相机（画中画）**：首页点稿件 →「悬浮到原相机」，或提词页右上角按钮。提词窗盖在苹果相机上，可拖动缩放，不录进视频。字号/背景不透明度/行距/边距/镜像可调；启动失败中文提示 + 重试；悬浮卡与首页横幅提供「停止悬浮」「回到提词」。
2. **统一提词引擎**：智能跟读 / 匀速滚动一键切换；识别失效自动回落匀速并在麦克风恢复后自动重启跟读；中断 / 线路变化自动恢复。
3. **提词页**：全屏看词、平滑滚动、逐字底块、已读变暗、拖动 + 惯性、双指缩放字号、轻点隐藏按钮、双击暂停、蓝牙键盘方向键 / 空格。
4. **拍摄页**：提词窗可拖动 / 双指缩放、点按对焦 + 曝光滑杆、倒计时、录制计时、美颜 / 提词 / 拍摄三面板、成片不含提词。
5. **台词库**：收藏、搜索、排序、只看收藏、复制、导入（txt/md/docx/doc/rtf、剪贴板）、五类模板、字数与预计时长、删除确认。
6. **编辑页**：目录跳段、`**加粗**` 标记、`#` 标题段、套用模板、实时统计。
7. **设置页**：跟读灵敏度、双击暂停、默认字号 / 行距 / 速度、悬浮窗参数、拍摄默认值、图文教程、复制诊断信息。

## 已知风险（必须真机验证）

1. **本机无 Xcode**（Windows，WSL 损坏），未编译。已做静态校验：31 个 Swift 文件括号 / 字符串配对、16 个新文件工程注册、Info.plist 解析、744 处跨文件成员引用核对、PiP API 签名对照 Apple 文档。仍可能有编译期问题，先跑一次 GitHub Actions 看日志。
2. **画中画行为依赖系统**：悬浮窗大小/位置由系统控制；`AVSampleBufferDisplayLayer` 是否尊重背景 alpha 不保证；画中画在后台是否持续喂帧、原相机录制时中断通知是否按时到达，需真机验证。
3. **原相机录制时麦克风被相机独占**：跟读自动切匀速，录完自动恢复。这是 iOS 机制，无法绕开。
4. **TextKit 1 提词视图**：通过 `UITextView(frame:textContainer:)` 传入 TextKit 1 栈；若某系统版本把 UITextView 升级为 TextKit 2，行矩形查询可能偏移（表现为滚动位置不对），需真机确认。
5. **App 内拍摄只支持竖屏**（页面锁定竖屏，保证成片方向）；横屏请用悬浮到原相机。
6. **音量键遥控未实现**（公开 API 不允许无副作用拦截）；蓝牙键盘 / 遥控器方向键与空格已支持。
7. **画中画 + 语音识别权限**：首次使用会依次弹麦克风、语音识别权限；若用户拒绝语音识别，自动回落匀速。
8. 旧版本稿件数据自动迁移（新增字段有默认值），但请在更新前确认首页稿件列表完整。

## 构建方式

- **GitHub Actions**（无需 Mac）：推送整个目录到 GitHub 仓库 `main`/`master` 分支，Actions 自动运行 `.github/workflows/build-ipa.yml`（macOS 15，`xcodebuild -scheme "提词器" -configuration Release`，未签名），产物 `TeleprompterApp-unsigned-ipa`。用 Zeus / SideStore / Sideloadly 以自己的 Apple ID 签名安装。
- **Mac**：Xcode 16 打开 `TeleprompterApp.xcodeproj`，选 Team，真机运行。

## 不在范围

会员 / 内购、云同步账号、AI 写稿、剪口播剪辑（README 已注明）。
