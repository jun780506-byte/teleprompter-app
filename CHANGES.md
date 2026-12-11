# 改动说明与验收核对（CHANGES.md）

## Run 57：跟读“指哪打哪”调速（有把握就快、没把握就停）

用户真机测 Run 56 反馈“有一点慢，能不能指哪打哪”。根因不是识别慢，是显示释放慢：Run 56 确认队列逐字滴出硬上限 4.0 字/秒、单帧 0.3 字，队列常积压 8~15 字，显示要 3~5 秒才追上刚读完的位置。本次只调跟读速度，界面保持 Run 56 暖光摄影棚改版不变，不改 Bundle ID（`com.liu.teleprompter`），不引入第三方 SDK 或新权限。

### 一、Run 57 改动文件与内容

1. `TeleprompterApp/Speech/TeleprompterTracker.swift`（主改）
   - 新增直通快车道 snap：`snapMinConfidence = 0.90`、`snapMaxSpanLength = 6`、`snapMaxIntervalSeconds = 1.0`。新确认同时满足置信度 >= 0.90、连续紧贴 `match.start <= alignedPosition + 1`、span <= 6 字、距上次确认 <= 1.0 秒时，`snapTo(match.position)` 同步把 `drippedPosition` 与 `displayPosition` 置为已确认位置，不进确认队列、不受滴出限速和单帧步长约束。直通目标永远是已确认的 `alignedPosition`，绝不超前到用户还没读到的字。
   - 前方仍有滞后积压（`alignedPosition - drippedPosition > 1.0`）时不直接清空队列跳字，该小段以 `ConfirmedSpan.isInstant = true` 入队，等前方积压滴完衔接时在 `stepDisplay` 里立即释放。
   - 积压追赶提速：`hardMaxDripRate` 4.0 -> 6.5 字/秒，新增 `minBacklogDripRate = 4.0`，`maxSingleFrameStep` 0.3 -> 0.35 字/帧（20Hz）。队列非空时按积压量分档滴速：积压 >= 8 字用 6.5 字/秒、4~8 字用 5.5 字/秒、更小至少 4.0 字/秒（不能只靠 `estimatedRate`，语速估算上限 4.5 字/秒，只靠它滴速永远到不了 6.5）。显示上限仍是已确认位置，提速只缩短滞后、不能产生超前；滞后大段仍走滴出不直通，只是约 1~2 秒追完 12 字积压。
   - 重同步/长跳一律不直通：跳跃 > 30 字的连续大段、长片段重对齐、两步确认重同步（`resyncAndEnqueue` / `forceResync`）全部 `isInstant: false` 走滴出。
   - 刹车不变：预测 `maxLookaheadChars = 2.0` 字、`maxLookaheadSeconds = 0.5` 秒、限当前句 `endOffset` 内不跨句，超时或无新识别归零；队列空且无新确认显示原地停住。`ConfirmDecision.accepted` 新增 `isSnapped` 标记供上层同步显示。

2. `TeleprompterApp/Speech/SpeechFollowManager.swift`（仅诊断行与直通同步）
   - 接受直通确认时调用既有 `syncPublishedIndices()` 立即同步句号/字号到界面，不等下一帧滴出。
   - 诊断行新增“瞬/滴”标记（`tracker.isRecentSnap() ? "瞬" : "滴"`，最近 2 秒内直通过显示“瞬”），其余诊断字段和重试按钮不动。

3. 未动文件（界面冻结与刹车保留）
   - 界面：`TeleprompterTheme.swift`、`ContentView.swift`、`EditorView.swift`、`RecorderView.swift` 未动。
   - `Camera/`、`Models/`、`Info.plist`、`project.pbxproj`、`.github/workflows/build-ipa.yml` 未动。
   - `SpeechRateEstimator.swift` 一个字未动（采样跨度 >= 2 秒、中值滤波、夹 1.5~4.5 字/秒、默认 3.0、丢弃 > 5.5 字/秒脉冲）；`ScriptAligner.swift` 未动（2 字就跟、同音容错、数字转口语保留）；45 秒轮换、两步重同步保留。

### 二、三条要求对照

1. 指哪打哪：新鲜、高置信、连续的小确认直通到位（四条件见上），不排队、不滴出。
2. 积压快速追赶：滴出上限 6.5 字/秒、单帧 0.35 字，有积压至少 4.0 字/秒；显示不超已确认位置，不会冲到用户前面再等。
3. 没把握就停：预测仍 2 字/0.5 秒不跨句、超时归零；无新识别显示停住；语速估算不动，避免重蹈 Run 36/53 语速爆表。

### 三、验证边界（如实汇报）

- 静态检查：括号配对、引用完整性（`ConfirmDecision.accepted` 三参数调用点、`ConfirmedSpan.isInstant` 全部构造点、`isRecentSnap` / `snapTo` 定义与调用）已核对；界面文件未动。VM 为 Linux 无 Xcode，编译靠 GitHub Actions。
- 必须真机验证（没经过用户真机测试就不算修好）：慢速逐字读是否逐字跟上、正常/快速读是否超前、停顿 3~5 秒是否停住不提前亮下一句、识别滞后一大段回来是否不乱跳且快速追上、长稿 3~5 分钟后半段是否仍灵敏、全屏/美颜/镜像/保存成片是否正常。

---


## Run 56：跟读“说一句跟一句、说一字到一字”防超前改造 + 暖光摄影棚全新改版

本次围绕 Run 56 两条目标实施，不改 Bundle ID（`com.liu.teleprompter`）、不引入第三方 SDK 或新权限，未触碰 `CameraManager.swift`、`BeautyFilter.swift`、`BeautyPreviewView.swift`、`Info.plist` 与 `.github/workflows/build-ipa.yml`。

---

### 一、Run 56 改动文件与内容摘要

1. `TeleprompterApp/Speech/TeleprompterTracker.swift`（250 行）
   - 分离 `alignedPosition`（对齐器前沿位置）与 `drippedPosition`（确认队列逐字释放给显示的位置）（L26-L30）。
   - 新增确认队列 `confirmedQueue: [ConfirmedSpan]`（L14-L18、L37、L162-L167）：对齐接受到的新确认 span 先入队，在 20Hz `stepDisplay`（L188-L239）中按 `min(4.0, max(1.5, estimatedRate))` 逐字释放给 `drippedPosition`，单帧步长封顶 `0.3` 字（L20-L21、L196-L197）。
   - 删除原 `diff > 25 -> 9.0 字/秒`、`diff > 12 -> 7.0 字/秒` 的加速追赶逻辑；`displayPosition` 严格只跟随 `drippedPosition`（L231-L236），队列空且无新识别时立即原地停住，不靠预测往前跑。
   - 收紧短时微预测 `predictedPosition`：上限由 3.5 字 / 0.75 秒压低为 `2.0` 字 / `0.5` 秒（L22-L23），且限制在当前句 `endOffset` 内；超过 0.5 秒无新确认或无新识别立即归零到 `drippedPosition`（L214-L227）。
   - 保留防死锁两步确认重同步 `evaluateAlignment`（L82-L148）与宽窗口 `forceResync`（L150-L160），并在非连续远跳确认后通过 `resyncAndEnqueue` 跳过空白区再逐字释放末尾段（L169-L183）。

2. `TeleprompterApp/Speech/SpeechRateEstimator.swift`（77 行）
   - 语速夹取范围由 `1.8 ~ 5.5 字/秒`（108 ~ 330 字/分）调整为 `1.5 ~ 4.5 字/秒`（90 ~ 270 字/分）（L21-L22）。
   - 默认初始语速由 `3.5 字/秒`（210 字/分）调整为 `3.0 字/秒`（180 字/分）（L19、L26），过滤瞬时 `> 5.5 字/秒` 滞后脉冲异常值（L54-L69）。

3. `TeleprompterApp/Speech/ScriptAligner.swift`（291 行）
   - 新增浮点显示位置映射 `sentenceAndReadCount(atDisplayPosition:)`（L73-L92）与 `sentenceIndex(atDisplayPosition:)`（L94-L104）：当显示停在句末边界（`clamped == sentence.endOffset`）时留在本句末尾、绝不提前切换或提前亮下一句首字，必须有进入下一句的已确认对齐并经确认队列释放跨过边界后才推进到下一句。
   - 保留 `allowShortImmediatePrefix`（L227-L235，对上 2 个字且零错字、高置信度 >= 0.90 紧贴起步）、拼音同音字容错及数字转口语。

4. `TeleprompterApp/Speech/SpeechFollowManager.swift`（437 行）
   - 对齐窗口锚点、语速采样位置、`upcomingContextualStrings()` 与 `retryFollowing()` 恢复点均改用 `tracker.alignedPosition`（L150、L209、L266、L291、L308、L409），确保滞后大段入队期间后续识别仍在正确位置续接。
   - 新文本回调触发 `tracker.noteRecognitionActivity()`（L193）；`measuredWordsPerMinute` 初始为 `180`、夹取为 `90 ~ 270`（L31、L136、L268）。
   - 新增 `setUserPaused(_:)`（L156-L169），暂停时冻结显示推进与识别推进，恢复后继续无缝跟读。
   - 诊断行 `updateDiagnosticsLine`（L413-L435）保留全量字段并细化为 `确%d/滴%.1f/显%.1f 队%d`，一眼可核对逐字释放状态。

5. `TeleprompterApp/Views/TeleprompterTheme.swift`（新增，64 行）与 `TeleprompterApp/Assets.xcassets/AccentColor.colorset/Contents.json`
   - 建立全新「暖光摄影棚（Warm Obsidian Studio）」设计系统：深暖曜石炭底色（`#121217`）、磨砂石板灰卡片（`#1E1E26`）与细描边，全新强调色改为**珊瑚朱红**（`0.96, 0.35, 0.25`），彻底替换旧版黑底 + 薄荷绿 + 白色圆角按钮，且全工程不使用黄色。

6. `TeleprompterApp/Views/ContentView.swift`（279 行）
   - 全新改版为暗色摄影棚稿件库：顶部暖光晕染与 `TELEPROMPTER STUDIO` 标题栏、概览卡片、编号徽章卡片列表（直接点击开录、支持卡片内编辑/删除按钮与长按菜单、空状态引导）。

7. `TeleprompterApp/Views/EditorView.swift`（176 行）
   - 全新改版为暗色创作台：胶囊顶栏（取消/保存）、独立标题与正文卡片、清空按钮、底部实时字数/句数/时长统计栏（按 180 字/分估算）。

8. `TeleprompterApp/Views/RecorderView.swift`（890 行）
   - 全新改版为全屏竖屏摄影棚提词台：保留全屏 9:16 美颜预览、自定义浮动顶栏（返回、标题、跟读/匀速状态、句数、录制指示、一键切摄、清晰度菜单）、暗色磨砂诊断栏（含重试按钮）、圆角提词浮层（不透明度 0%~100% 可调，纯白字不变色 + 珊瑚朱红淡/深底块逐字高亮 + 当前句左侧指示条）、珊瑚进度条与摄影棚控制坞（暂停/继续、回开头、美颜、设置、快门式开始/停止录像按钮）、磨砂暗色美颜面板与设置面板（全部开关与滑块完整保留）、同心圆环 3-2-1 倒计时与保存成功提示。
   - 匀速回落速度范围同步调整为 `90 ~ 270 字/分`（L715）；暂停按钮联动调用 `follow.setUserPaused(isPaused)`（L348）。

9. `TeleprompterApp.xcodeproj/project.pbxproj`
   - 将新增的 `TeleprompterTheme.swift` 注册入 `PBXBuildFile`、`PBXFileReference`、`Views` `PBXGroup` 与 `PBXSourcesBuildPhase`，`PRODUCT_BUNDLE_IDENTIFIER = com.liu.teleprompter` 与 `IPHONEOS_DEPLOYMENT_TARGET = 17.0` 保持不变。

---

### 二、两条核心目标对照核对

1. **跟读“说一句跟一句、说一个字到一个字”**
   - 仅由已确认驱动：`TeleprompterTracker.stepDisplay`（L231-L236）目标固定为 `drippedPosition`，不跟随预测位置前跑。
   - 预测双限与归零：`maxLookaheadChars = 2.0`、`maxLookaheadSeconds = 0.5`（L22-L23），超时或无新识别立即归零，且受当前句 `endOffset` 约束（L214-L227）。
   - 无新识别即停：队列空且无新确认时 `diff <= 0.001`，`displayPosition` 原地停住，不外推滚动。
   - 确认队列逐字滴出：`confirmedQueue` 排队 + `hardMaxDripRate = 4.0` 字/秒（240 字/分）+ `maxSingleFrameStep = 0.3` 字/帧（20Hz 下）（L20-L21、L196-L211）。
   - 语速压低：`SpeechRateEstimator` 夹在 `1.5 ~ 4.5` 字/秒（90 ~ 270 字/分），已移除 9.0 / 7.0 字/秒加速追赶。
   - 按句推进：`ScriptDocument.sentenceAndReadCount(atDisplayPosition:)`（`ScriptAligner.swift` L73-L92）在句末边界停在本句，绝不提前亮下一句。
   - 诊断栏保留：`SpeechDiagnosticsBar`（`RecorderView.swift` L735-L798）与 `SpeechFollowManager.updateDiagnosticsLine`（L413-L435）完整保留全部状态与重试按钮。

2. **界面全新改版（暖光摄影棚风格）**
   - 首页（`ContentView.swift`）、编辑页（`EditorView.swift`）、录制页（`RecorderView.swift`）、诊断栏、高亮样式均已统一为深暖曜石炭 + 珊瑚朱红视觉体系，与旧版黑底薄荷绿白按钮完全区隔。
   - 红线全部守住：提词字纯白、高亮不用黄色也不用薄荷绿；提词仍在 SwiftUI 浮层不进录像；`CameraManager.portraitFrame` 9:16 全屏、美颜默认 40% 与磨皮上限 0.55、1080p 10Mbps / 4K 20Mbps 码率、镜像所见即所得均未破坏。

---

### 三、Run 56 验证边界说明（如实汇报）

- **仅通过静态检查的项目（本机为 Windows，无 macOS / Xcode）**：
  - 全工程 15 个 `.swift` 文件均已在 `project.pbxproj` 正确注册，且通过 Python 脚本校验括号/大括号/方括号配对、无残留 `.yellow` 或旧薄荷绿硬编码色值。
  - `Info.plist` Bundle ID（`com.liu.teleprompter`）与 4 项权限键完整，`AccentColor.colorset/Contents.json` 为合法 JSON。
  - **未在本机运行 `xcodebuild` 编译，未生成真机安装包**。
- **必须在 iPhone 真机验证的项目（没经过用户真机测试就不算修好）**：
  1. Xcode 16 / GitHub Actions 云端编译 `TeleprompterApp.xcodeproj` 一次通过。
  2. **真机跟读实测（必测生死线）**：慢速一字一字念是否一字一字亮；停顿 3~5 秒是否立即停住不动、不提前亮下一句；识别滞后 3~4 秒一次返回大段文本时是否以 <= 4.0 字/秒逐字释放、不跳跃不冲段；45 秒轮换前后是否稳态无衰减。
  3. **真机界面与录像实测**：新版暖光摄影棚 UI 在真机各尺寸屏幕上的排布与面板操作流畅度，以及全屏 9:16、美颜 40%、镜像、1080p/4K 成片无提词残留验证。

---

# 历史版本记录：Run 55（保留）

本节保留 Run 55 改动说明与验收核对，围绕“智能跟读核心重写（对标芦笋提词器：平滑逐字、不跳不卡、快慢跟人、长文稿不衰减）”与 5 条验收标准展开，不改 Bundle ID（`com.liu.teleprompter`）、不引入任何第三方 SDK 或联网依赖。

---

## 零、用户补充定制（2026-12-11“定制点，别卡了”，在 agy 交付后由人工按用户习惯微调）

用户原话要求跟读按他的个人习惯调，不要按通用默认：对上 2 个字就跟、快慢跟他实际语速、显示逐字走不跳、长稿长时间不衰减不乱。核对 agy 交付后发现前三点已满足，但“2 字就跟”只做了半截：`SpeechFollowManager` 里 `allowImmediatePrefix` 只在开头（`confirmed <= 4`）或识别文本 ≤ 6 字时才开，中间段落仍走常规 ≥ 5 字门槛；且即时分支阈值是 ≥ 3 字。已做两处微调（其余 agy 代码不动）：

- `TeleprompterApp/Speech/ScriptAligner.swift`（`align` 内即时分支）：`ex >= 3` 改为 `ex >= 2`，仍要求 `er == 0`（零错字）且置信度 `>= 0.90`、匹配起点紧贴 `confirmed`（`globalStart <= confirmed + 1`）。
- `TeleprompterApp/Speech/SpeechFollowManager.swift`（`alignAndAdvance`）：`allowImmediatePrefix` 由 `(confirmed <= 4) || (normalizedRecent.count <= 6)` 改为全程 `true`；真正的大跳（> 30 字）仍走 `TeleprompterTracker.evaluateAlignment` 的两步确认防呆，不会因此乱跳。

其余三点在 agy 交付中已有对应实现：快慢跟人见 `SpeechRateEstimator`（最近 8 秒增量中值、夹 108~330 字/分）；显示逐字走见 `TeleprompterTracker.stepDisplay`（单向递增、单帧 ≤ 0.45 字）；长稿不衰减见 45 秒无缝轮换 + `preservedTail` + 每句 `Equatable` 隔离重绘。两处微调同样未经真机验证，需用户实测。

---

## 一、改动的文件列表与内容摘要

### 1. 新增文件（跟读核心模块化拆分）
- `TeleprompterApp/Speech/TextNormalizer.swift`（189 行）
  - 统一标点过滤集合 `ignoredCharacters`（L12），与逐字高亮严格共用同一套去标点规则。
  - 实现 `normalizeWithMapping`（L44）：把全半角、大小写、阿拉伯数字串（如 `30` -> `三十`、`2026` -> `二零二六`）转为统一对齐字符，同时保留反向字符下标映射 `originalIndices`，保证展开后逐字高亮不错位。
  - 实现基于系统内置 `StringTransform(.toLatin / .stripDiacritics)` 的拼音同音字缓存 `areHomophones`（L181），解决 `意志/毅`、`在/再` 等识别同音错字。
- `TeleprompterApp/Speech/ScriptAligner.swift`（260 行）
  - 定义全局字符索引 `ScriptSentence`（L15）与 `ScriptDocument`（L32），统一用 `[Character]` 下标。
  - 实现基于局部动态规划（Banded Local DP）的滚动窗口对齐 `ScriptAligner.align`（L93）：在 `confirmed - 20` 至 `confirmed + 120` 窗口内匹配（每次约 5000 次运算，耗时 < 0.1ms），取代原 Run 54 的三重循环（最高 350 万次运算）。
  - 优先锁定延伸至识别尾部最末 0~2 字的最新语音，支持错字/漏字/多字及同音字容错；满足常规 `>= 5` 字且置信度 `>= 0.75`，同时在紧贴 `confirmed` 起步时允许 `>= 3` 个连续精确字即刻启动（“说超过 2 个字就跟”）。
- `TeleprompterApp/Speech/SpeechRateEstimator.swift`（77 行）
  - 仅使用音频流单调时钟 `audioTime`（来自 `numSamples / sampleRate` 与 PTS 增量）计算最近 8 秒增量中值语速（L29），严禁使用回调墙钟间隔或累计平均。
  - 合并 1 秒内突发批量回调采样，丢弃 `dt < 2.0s` 或瞬时 `> 6.0 字/秒` 的成段回归假象，最终夹在 `1.8 ~ 5.5 字/秒`（108 ~ 330 字/分），跨 45 秒任务轮换不重置语速。
- `TeleprompterApp/Speech/TeleprompterTracker.swift`（187 行）
  - 严格分离 `confirmedPosition`（唯一权威）、`predictedPosition`（短时预测，最多超前 3.5 字、最多持续 0.75 秒）、`displayPosition`（20Hz 逐字平滑显示，单帧步长封顶 0.45 字，**绝不后退、绝不跳字**）。
  - 修复原 Run 54 中 `sinceConfirm > 1.0s` 时 `predictedPosition` 回弹导致 `displayPosition` 倒退 3~4 字的跳跃 Bug（L132）。
  - 实现 `evaluateAlignment`（L48）：区分“滞后回来一大段连续文本”（顺延接纳）与“无关乱跳”（单次拒绝并挂起候选，仅当后续连续推进一致命中同一前向区域时才允许防死锁重同步）。
- `TeleprompterApp/Speech/SpeechRecognitionManager.swift`（366 行）
  - **单一音频流驱动**：优先全程接收 `CameraManager` 的 `AVCaptureAudioDataOutput` 音频帧（预览与录像同一路），开录/停录不再切换数据源、不再与 `AVAudioEngine` 抢麦克风（`AVAudioEngine` 仅作无相机音频时的回落）。
  - 使用 `requestLock`（`NSLock`）保护跨队列的 `activeRequest` 与连续单调音频时钟 `sessionAudioSeconds`（L136），消除数据竞态。
  - 修复原 `preservedTail` 被新任务空文本覆盖的 Bug，在 45 秒主动平滑轮换（`rotateTask`, L120）前先保存上一段尾部 80 字再清零累计，同时更新 `contextualStrings` 为当前确认位置起的后 12 句，且不丢音频帧。

### 2. 修改文件
- `TeleprompterApp/Speech/SpeechFollowManager.swift`（412 行）
  - 重写为四层门面控制器，拆分 `SpeechDiagnostics`（L16）与 `SpeechFollowManager`（L25），避免诊断秒数跳变高频触发 `RecorderView` 整页重绘。
  - 增加长卡死兜底扫描 `tryAntiDeadlockWideScanIfNeeded`（L266），若连续说话 > 6 秒且常规窗口无匹配，则在 `+100 ~ +420` 字区做二次确认重同步，杜绝短稿/长稿死锁。
  - 20Hz 显示平滑定时器 `startDisplayTimer`（L299）与 45 秒平滑轮换/10 秒断流恢复看门狗 `startWatchdogTimer`（L332）。
- `TeleprompterApp/Camera/BeautyFilter.swift`（82 行）
  - 将默认美颜总强度调整为 `0.4`（40%，位于 30-50% 建议区间，L18），磨皮混合上限保持 `0.55`（L45），并为 `CIMix` 增加 `CIDissolveTransition` 兜底防止滤镜不可用时退化为纯模糊。
  - 移除卡顿且边缘糊的 `BackgroundBlurSettings` 与 `applyBackgroundBlur`。
- `TeleprompterApp/Camera/CameraManager.swift`（679 行）
  - 移除 `Vision` 人像分割（`VNGeneratePersonSegmentationRequest`）相关代码，消除每隔 3 帧同步分割造成的掉帧与拖影。
  - 保留 Run 53 修复的全屏 9:16 `portraitFrame`（L471）、`1080p 10Mbps / 4K 20Mbps` 编码码率（L298）与唯一一次镜像翻转（L533）。
  - `checkPermissionAndStart` 依次检查相机与麦克风权限（L150）；`configureAudioSession`（L224）显式配置 `.playAndRecord` + `.videoRecording` 并关闭 `automaticallyConfiguresApplicationAudioSession`；使用 iOS 17 `videoRotationAngle = 90`（L209）；音频输出全程喂给语音识别并在多声道时混为单声道 PCM（`monoPCMBuffer`, L622）；修复 `switchCamera` / `setQuality` 在后台线程直接修改 `@Published` 的问题。
- `TeleprompterApp/Models/Script.swift`（120 行）
  - 保持按句号/问号/感叹号/换行切句，对超过 45 字的超长句按逗号/分号进一步切分（L12），防止长段落无法平滑滚动。
- `TeleprompterApp/Views/RecorderView.swift`（600 行）
  - 移除背景虚化开关与滑块（L309 附近设置面板）。
  - 抽取独立诊断子视图 `SpeechDiagnosticsBar`（L475）和 `Equatable` 句行视图 `SentenceRowView`（L526），长文稿逐字高亮时仅重绘当前句，消除长稿随字数增长导致的 UI 掉帧。
  - 在 `onAppear` 全程绑定 `camera.onAudioSampleBuffer / onAudioBuffer`；3-2-1 倒计时期间调用 `follow.setCountdownPaused(true)` 屏蔽倒计时杂音；停止录像后不打断跟读；将 `.onChange(of: camera.videoQuality)` 从 `Menu` 移到外层视图树（L266）。
- `TeleprompterApp.xcodeproj/project.pbxproj`
  - 将新增的 5 个 `.swift` 文件注册进 `PBXBuildFile`、`PBXFileReference`、`Speech` `PBXGroup` 与 `PBXSourcesBuildPhase`，保持 Bundle ID `com.liu.teleprompter` 与 `IPHONEOS_DEPLOYMENT_TARGET = 17.0` 不变。

---

## 二、5 条验收标准核对说明

1. **全屏（9:16 竖屏铺满，无黑边）**
   - 保留 Run 53 修复：`CameraManager.portraitFrame(from:)`（`CameraManager.swift` L471-520）在源头统一按 9:16 裁剪并缩放至 `(0, 0, 1080, 1920)` 或 `(0, 0, 2160, 3840)`，`processVideoSampleBuffer`（L543-548）在滤镜后二次兜底归一化，预览 `BeautyPreviewView.draw(in:)`（`BeautyPreviewView.swift` L67-121）按 `aspectFill` 填满 Metal 纹理，`RecorderView`（`RecorderView.swift` L40-42）以 `.ignoresSafeArea()` 铺满全屏。
2. **美颜（强度 30-50%、混合上限 0.55、分辨率和码率不变）**
   - `BeautySettings.default.intensity = 0.4`（40%，`BeautyFilter.swift` L18，UI 默认提示同步为 40% `RecorderView.swift` L286）；磨皮混合比例上限严格限制为 `min(0.55, smoothAmount * 0.55)`（`BeautyFilter.swift` L45）；录像编码参数保持 1080p `10_000_000` bps / 4K `20_000_000` bps（`CameraManager.swift` L298）。
3. **背景虚化评估与结论**
   - **经评估决定不做**：iOS 免费系统 `Vision`（`VNGeneratePersonSegmentationRequest`）在 1080p/4K 实时录像中若逐帧高精度分割会导致严重掉帧发热，若隔 3 帧缓存 mask 则人像移动时边缘出现明显重影/毛边，达不到“流畅且边缘干净”的要求。按要求已移除原半成品虚化开关与 Vision 分割开销，保证预览与录像流畅度。
4. **跟读灵敏（最核心、生死线）**
   - 响应快（说 2 个字就跟）：`ScriptAligner.align` 的 `allowShortImmediatePrefix` 分支在紧贴 `confirmed` 起步时 `>= 2` 个连续精确字即推进（`ScriptAligner.swift` L213-222，用户定制：全程常开，见本文档第零节），且通过数字转口语与拼音同音字容错避免因同音错字或阿拉伯数字卡死（`TextNormalizer.swift` L44-188）。
   - 逐字高亮、白字薄荷绿：`SentenceRowView`（`RecorderView.swift` L526-599）使用 `accentColor`（薄荷青绿 `0.16, 0.65, 0.55`）作背景高亮块，全句文字保持 `.white` 不变色，且使用与 `ScriptDocument` 完全一致的 `TextNormalizer.isIgnored` 切分。
   - 长时间/长文稿不衰减：`SpeechRecognitionManager` 仅对最近 250 字做归一化（L271），每 45 秒无缝轮换任务不中断音频流、不清空语速、先转存 `preservedTail`（L120）；`SentenceRowView: Equatable` 隔离每句重绘（L526）。
   - 显示位置绝不跳：`TeleprompterTracker.stepDisplay` 单向递增、单帧步长封顶 0.45 字（`TeleprompterTracker.swift` L132-177），彻底消除原预测回弹导致的回跳与跨句跳跃。
5. **其他（同机边录边看、背景透明度、镜像所见即所得、本地保存、工程结构）**
   - 同机录制与悬浮提词不进成片（`RecorderView.swift` L39-125）；提词背景不透明度 `0%~100%` 可调（`RecorderView.swift` L316）；镜像开关同步控制 `CameraManager.mirrorMode` 在像素级唯一翻转一次（`CameraManager.swift` L533），预览与成片一致；稿件继续通过 `ScriptStore` 本地 `UserDefaults` JSON 持久化；Bundle ID `com.liu.teleprompter` 未变更。

---

## 三、验证边界说明（如实汇报）

### 仅通过静态检查的项目（本机无 macOS / Xcode）
- 本机环境为 Windows，未运行 `xcodebuild` 编译、未生成 `.ipa`。
- 已通过 Python 静态检查脚本验证：
  - `TeleprompterApp/` 下全部 14 个 `.swift` 文件均已在 `project.pbxproj` 的 `PBXBuildFile`、`PBXFileReference`、`PBXGroup` 与 `PBXSourcesBuildPhase` 中正确注册，无重复 ID 或漏加文件。
  - `Info.plist` 与 `project.pbxproj` 的 Bundle ID 均为 `com.liu.teleprompter`，Deployment Target 为 `17.0`，现有相机/麦克风/语音识别/相册权限键完整，未引入需要新权限或第三方依赖的代码。
  - 所有 `.swift` 文件大括号/圆括号/方括号配对、无残留 `Vision` / `backgroundBlur` 引用；iOS 17 API（`videoRotationAngle`）及 Foundation/Speech/AVFoundation/CoreImage/MetalKit import 经人工逐行核对正确。

### 必须在 iPhone 真机验证的项目（未真机实测不算修好）
1. **Xcode 16 真机编译 / GitHub Actions 云端打包**：确认新增 5 个文件与 iOS 17 API 一次编过无报错。
2. **智能跟读实机表现（核心）**：
   - 短稿与 3~5 分钟长稿从头到尾连续口播，验证 45 秒无缝轮换前后不卡、不丢位、不衰减；
   - 快说、慢说、停顿 3~5 秒、故意错字/念数字（如“三十次”被识别成“30次”）、识别滞后 3~4 秒返回整段文本时，验证是否逐字平滑追赶、不跳不卡死；
   - 确认点击“开始录像”倒计时 3-2-1 到开录、以及“停止录像”全过程中语音识别不中断、不与录像冲突。
3. **录像全屏、美颜与镜像**：真机前/后摄、1080p/4K 档位实测预览与相册成片均无黑边、音画同步、无闪退、美颜效果自然不糊细节、镜像开关所见即所得。
