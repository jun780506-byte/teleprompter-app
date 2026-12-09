# 提词器（原生 iOS App）

SwiftUI 原生 iOS 提词器，替代芦笋提词器。**全部免费、无会员、无内购、无第三方收费 SDK。**

## 它能做什么（对标芦笋核心）

| 功能 | 怎么做 |
|---|---|
| App 内录像时看词 | App 内用 AVFoundation 前置/后置摄像头录像，提词大字黑底浮在相机预览上方。提词是 SwiftUI 图层，不进录像管线，**录出来的视频里没有提词**（隐形提词） |
| 智能跟读（默认） | iOS Speech 框架 `SFSpeechRecognizer`（中文 zh-CN）实时识别，读到哪滚到哪、高亮当前句，停顿就停、快就快，读错/跳词自动重新定位；识别失败自动回落匀速模式 |
| 美颜（新增） | **只用 iOS 自带 CoreImage，不用收费 SDK。** 开关一键关，总强度滑块 0–100%（默认 50%），另有磨皮、美白/提亮两个分项滑块。预览和成片用同一套处理：`AVCaptureVideoDataOutput` 逐帧取画面 → CoreImage 磨皮+提亮 → Metal 预览 + `AVAssetWriter` 写成 MP4，所以**预览看到的美颜效果就是录出来的效果**，不是只有预览好看 |
| 字号 / 速度 / 透明度 / 镜像 | 字号 24–72，匀速 0.5x–2x，提词背景不透明度可调，镜像模式配合提词器硬件反着显示 |
| 倒计时 / 进度 / 暂停 | 3-2-1 倒计时后开录，进度条显示当前句，暂停/继续、回到开头 |
| 多篇稿子本地保存 | UserDefaults 存 JSON，关掉 App 再打开稿子还在；首页可新建、编辑、删除 |
| 清晰度 | 1080p / 4K 可选，前后摄可切换 |

## 先说清楚的限制（别被网页版的坑再坑一次）

1. **iOS 不允许任何 App 悬浮盖在苹果原相机 App 上面。** 所以本 App 不承诺“盖在原相机上”，正确做法是 App 内自己录像，画质用同一颗摄像头传感器，1080p/4K 可选。
2. **美颜是免费近似效果，不是收费 SDK 的效果。** CoreImage 没有现成美颜滤镜，这里是高斯模糊混合 + 提曝光/亮度（见 `Camera/BeautyFilter.swift` 注释）。优点是实时、免费、不联网；缺点是磨皮会轻微影响画面细节，不能像收费 SDK 那样只对皮肤区域生效、完全不碰眼睛嘴唇。强度上限已压住（混合比例最高 0.55），保住大部分细节。
3. **智能跟读中文识别需要联网或已下载中文语音模型**（iOS 系统限制），没网/没权限时自动回落匀速，不会卡住。
4. **录像前会先停跟读、放开麦克风**（见 `RecorderView.toggleRecording()`），否则 iOS 可能误判“通话中”而拦住录像——网页版之前就踩过这个坑。

## 工程结构

```
TeleprompterApp.xcodeproj/     Xcode 工程（iOS 17.0+，Swift 5，Bundle ID com.liu.teleprompter）
TeleprompterApp/
  TeleprompterAppApp.swift     入口
  Models/Script.swift          稿子模型 + 本地保存（UserDefaults JSON）
  Camera/
    BeautyFilter.swift         美颜：CoreImage 磨皮 + 美白/提亮，强度 0-100%
    CameraManager.swift        相机采集 + 美颜帧处理 + AVAssetWriter 录像 + 保存到相册
    BeautyPreviewView.swift    Metal 预览（显示美颜后的帧，不用原始预览层）
  Speech/SpeechFollowManager.swift   智能跟读：SFSpeechRecognizer 实时匹配
  Views/
    ContentView.swift          首页稿子列表
    EditorView.swift           新建/编辑稿子
    RecorderView.swift         录制页：预览 + 提词浮层 + 美颜/设置面板 + 倒计时
  Info.plist                   权限说明：相机、麦克风、语音识别、相册
  Assets.xcassets/             App 图标占位（需在 Xcode 里补一张 1024 图）
.github/workflows/build-ipa.yml   GitHub Actions 云端编译未签名 IPA
```

## 1. 在 Mac 上编译（有 Mac 最直接）

1. 用 Xcode 16 打开 `TeleprompterApp.xcodeproj`
2. 选自己的 Team（免费 Apple ID 也可以），Bundle ID 如被占用就改一个，例如 `com.liu.teleprompter2`
3. 真机运行：选你的 iPhone，点运行；第一次会提示信任开发者证书，在手机 设置 → 通用 → VPN 与设备管理里信任

需要打开的权限（已在 `Info.plist` 里写好说明）：相机、麦克风、语音识别、相册（保存视频）。

## 2. 没有 Mac：用 GitHub Actions 云端编译未签名 IPA

本机是 Linux，没有 Xcode，**不能在本机编译出 IPA**，已如实说明，不编造。

办法是把这个文件夹推到 GitHub，让 GitHub 的 macOS 机器编译：

```bash
cd ~/workspace/teleprompter-app
git init
git add .
git commit -m "提词器原生 App v1.0（含美颜）"
# 在 GitHub 上新建一个空仓库（名字例如 teleprompter-app），不要勾选 README
git remote add origin https://github.com/<你的用户名>/teleprompter-app.git
git push -u origin main
```

推完后：GitHub 仓库 → Actions → 等 `Build unsigned IPA` 跑完 → 下载产物 `TeleprompterApp-unsigned-ipa`（里面是 `TeleprompterApp-unsigned.ipa`）。

> 注意：这一步需要你自己的 GitHub 账号和登录，助手不能代你注册/登录 GitHub。推代码这一步是你自己点一下。

## 3. 安装未签名 IPA（Zeus / SideStore 自签）

和之前装 Muse 分身一样，用你已有的 Zeus / SideStore 路线：

1. 把未签名 IPA 传到手机（用 Zeus 的导入 / 文件 App 打开）
2. 用你的免费 Apple ID 签名安装
3. 免费 Apple ID 的限制（先说清楚）：
   - 一台手机最多同时装 3 个自签 App
   - 证书只有 **7 天**，到期前要在 Zeus 里 Refresh / 重装续签，否则 App 打不开
   - Bundle ID 建议保持 `com.liu.teleprompter`，如提示已被占用就改一个后缀
4. 装好后第一次打开，允许相机、麦克风、语音识别、相册权限

如果 Zeus 续签那套你现在走不通（之前 LocalDevVPN 那边有过问题），也可以用笔记本 iLoader 重装续签，和之前续 Muse 分身的方法一样。

## 使用方法

1. 打开 App，首页点 `+` 新建稿子，粘贴你的口播稿，保存
2. 点一篇稿子进录制页：先在全屏提词里用智能跟读完整念一遍，App 会记住你的语速
3. 点「美颜」：开关打开，**总强度默认 50%**，想更自然就往低调（20–30%），想更亮就把美白往上调；一键关就是开关关掉
4. 点「开始录像」：3-2-1 倒计时后开录，提词自动滚，录完点停止，视频自动存到相册，里面没有提词、带美颜

## 已知待真机验证（没编造）

- [ ] Xcode 真机编译是否一次通过（本机无 Xcode，无法验证；GitHub Actions 是下一步）
- [ ] 美颜在真机前摄 1080p/4K 下是否流畅、不发烫（逐帧 CoreImage 处理在老机型上可能掉帧，强度高时更明显）
- [ ] 智能跟读在真实口播、环境音下的定位准不准
- [ ] 前摄成片方向、镜像是否和系统相机一致
- [ ] App 图标还是占位，需要补一张 1024x1024 图

## 版本

v1.0 — 2026-12-09：原生 App 工程 + 智能跟读 + 美颜（CoreImage，预览与成片一致）。
