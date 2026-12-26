import SwiftUI
import UIKit

// MARK: - 通用组件（深色摄影棚风统一；关键按钮都带文字，适合 40~60 岁用户）

/// 大按钮：主按钮珊瑚渐变、次按钮石板灰、录制朱红
struct StudioBigButton: View {
    enum Style {
        case primary
        case secondary
        case record
        case tinted(Color)
    }

    let title: String
    var systemImage: String? = nil
    var subtitle: String? = nil
    var style: Style = .primary
    var disabled: Bool = false
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                HStack(spacing: 8) {
                    if let systemImage {
                        Image(systemName: systemImage)
                            .font(.system(size: 17, weight: .semibold))
                    }
                    Text(title)
                        .font(.system(size: 16, weight: .bold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 12))
                        .opacity(0.85)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
            .foregroundStyle(foreground)
            .frame(maxWidth: .infinity)
            .padding(.vertical, subtitle == nil ? 13 : 9)
            .background(background, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.5 : 1)
    }

    private var background: AnyShapeStyle {
        switch style {
        case .primary:
            return AnyShapeStyle(StudioTheme.coralGradient)
        case .secondary:
            return AnyShapeStyle(StudioTheme.cardElevated)
        case .record:
            return AnyShapeStyle(StudioTheme.recordGradient)
        case .tinted(let color):
            return AnyShapeStyle(color.opacity(0.18))
        }
    }

    private var foreground: Color {
        switch style {
        case .primary, .record:
            return .white
        case .secondary:
            return StudioTheme.ivory
        case .tinted(let color):
            return color
        }
    }

    private var borderColor: Color {
        switch style {
        case .primary, .record:
            return Color.white.opacity(0.08)
        case .secondary:
            return StudioTheme.hairline
        case .tinted:
            return Color.white.opacity(0.08)
        }
    }
}

/// 小圆形/胶囊图标文字按钮（顶部栏用）
struct StudioIconButton: View {
    let title: String
    var systemImage: String? = nil
    var tint: Color = StudioTheme.ivory
    var background: Color = StudioTheme.card.opacity(0.78)
    var disabled: Bool = false
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 14, weight: .semibold))
                }
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 13)
            .frame(height: 36)
            .background(background, in: Capsule())
            .overlay(Capsule().strokeBorder(StudioTheme.hairline, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
    }
}

/// 滑杆行：标题 + 右侧数值胶囊 + Slider
struct StudioSliderRow: View {
    let title: String
    var subtitle: String? = nil
    let valueText: String
    @Binding var value: Double
    var range: ClosedRange<Double>
    var step: Double = 1
    var disabled: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(StudioTheme.ivory.opacity(disabled ? 0.45 : 0.95))
                    if let subtitle {
                        Text(subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(StudioTheme.sand)
                    }
                }
                Spacer()
                Text(valueText)
                    .font(.system(size: 13, weight: .bold, design: .monospaced))
                    .foregroundStyle(disabled ? StudioTheme.sand : StudioTheme.coral)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(StudioTheme.cardElevated, in: Capsule())
            }
            Slider(value: $value, in: range, step: step)
                .tint(StudioTheme.coral)
                .disabled(disabled)
        }
    }
}

/// 开关行：标题 + 可选副标题 + Toggle
struct StudioToggleRow: View {
    let title: String
    var subtitle: String? = nil
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(StudioTheme.ivory)
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(StudioTheme.sand)
                }
            }
        }
        .tint(StudioTheme.coral)
    }
}

/// 选择行：标题 + 右侧 Menu
struct StudioPickerRow<T: Hashable>: View {
    let title: String
    var subtitle: String? = nil
    let options: [T]
    let label: (T) -> String
    @Binding var selection: T

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(StudioTheme.ivory)
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(StudioTheme.sand)
                }
            }
            Spacer()
            Menu {
                ForEach(options, id: \.self) { option in
                    Button {
                        selection = option
                    } label: {
                        if option == selection {
                            Label(label(option), systemImage: "checkmark")
                        } else {
                            Text(label(option))
                        }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Text(label(selection))
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(StudioTheme.ivory)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(StudioTheme.coral)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(StudioTheme.cardElevated, in: Capsule())
            }
        }
    }
}

/// 弹层顶部：标题 + 完成按钮
struct StudioSheetHeader: View {
    let title: String
    var subtitle: String? = nil
    var closeTitle: String = "完成"
    var onClose: () -> Void

    var body: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 19, weight: .bold, design: .rounded))
                    .foregroundStyle(StudioTheme.ivory)
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(StudioTheme.sand)
                }
            }
            Spacer()
            Button(action: onClose) {
                Text(closeTitle)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(StudioTheme.coralGradient, in: Capsule())
            }
            .buttonStyle(.plain)
        }
    }
}

struct StudioSectionTitle: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(StudioTheme.sand)
            .textCase(.uppercase)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 两段式选择器（智能跟读 / 匀速滚动 等）
struct StudioSegmentPicker<Option: Hashable>: View {
    let options: [Option]
    let label: (Option) -> String
    var systemImage: ((Option) -> String)? = nil
    @Binding var selection: Option

    var body: some View {
        HStack(spacing: 6) {
            ForEach(options, id: \.self) { option in
                let isSelected = option == selection
                Button {
                    selection = option
                } label: {
                    HStack(spacing: 6) {
                        if let systemImage {
                            Image(systemName: systemImage(option))
                                .font(.system(size: 14, weight: .semibold))
                        }
                        Text(label(option))
                            .font(.system(size: 14, weight: .semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .foregroundStyle(isSelected ? .white : StudioTheme.sand)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background(
                        isSelected ? AnyShapeStyle(StudioTheme.coralGradient) : AnyShapeStyle(Color.white.opacity(0.06)),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .background(Color.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 15, style: .continuous))
    }
}

/// 提示条（顶部弹出后自动消失）
struct StudioToastModifier: ViewModifier {
    @Binding var message: String?

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if let message {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(StudioTheme.coral)
                        Text(message)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(StudioTheme.ivory)
                            .lineLimit(2)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)
                    .studioPanel(cornerRadius: 22)
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.25), value: message)
    }
}

extension View {
    func studioToast(_ message: Binding<String?>) -> some View {
        modifier(StudioToastModifier(message: message))
    }
}

/// 面板卡片容器
struct StudioCardModifier: ViewModifier {
    var cornerRadius: CGFloat = 18
    var padding: CGFloat = 14

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(StudioTheme.card)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(StudioTheme.hairline, lineWidth: 1)
            )
    }
}

extension View {
    func studioCard(cornerRadius: CGFloat = 18, padding: CGFloat = 14) -> some View {
        modifier(StudioCardModifier(cornerRadius: cornerRadius, padding: padding))
    }
}

// MARK: - 提词进度条（提词页与拍摄页共用；自己观察引擎）

struct PrompterProgressRow: View {
    @ObservedObject var engine: PrompterEngine
    var trailingText: String = "轻点屏幕隐藏按钮"

    var body: some View {
        VStack(spacing: 6) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.14))
                    Capsule()
                        .fill(StudioTheme.coralGradient)
                        .frame(width: max(6, geo.size.width * engine.progress))
                        .animation(.easeOut(duration: 0.25), value: engine.progress)
                }
            }
            .frame(height: 5)
            HStack {
                Text("进度 \(Int(engine.progress * 100))% · 第 \(min(engine.currentSentenceIndex + 1, max(engine.sentenceCount, 1))) / \(max(engine.sentenceCount, 1)) 句")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(StudioTheme.sand)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer()
                if !trailingText.isEmpty {
                    Text(trailingText)
                        .font(.system(size: 10))
                        .foregroundStyle(StudioTheme.sand.opacity(0.7))
                        .lineLimit(1)
                }
            }
        }
    }
}

// MARK: - 暂停 / 继续胶囊（观察引擎，拍摄页提词窗标题栏用）

struct PrompterPauseChip: View {
    @ObservedObject var engine: PrompterEngine

    var body: some View {
        Button {
            engine.togglePause()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: engine.isPaused ? "play.fill" : "pause.fill")
                    .font(.system(size: 10, weight: .bold))
                Text(engine.isPaused ? "继续" : "暂停")
                    .font(.system(size: 11, weight: .bold))
            }
            .foregroundStyle(engine.isPaused ? StudioTheme.coral : StudioTheme.ivory)
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(Color.white.opacity(0.1), in: Capsule())
        }
        .buttonStyle(.plain)
    }
}
