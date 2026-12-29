import AppKit
import SwiftUI

/// 应用外观偏好（跟随系统 / 浅色白天 / 深色黑夜）。
enum AppAppearancePreference: String, CaseIterable, Identifiable, Sendable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }

    var symbolName: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max.fill"
        case .dark: return "moon.stars.fill"
        }
    }

    /// 对应 `Localizable.xcstrings` 的外观名称键。
    var titleKey: String { "appearance.\(rawValue)" }
}

/// 外观模式持久化接口（生产用 UserDefaults，单测可注入内存实现）。
protocol AppearancePreferenceStore: Sendable {
    func loadAppearance() -> AppAppearancePreference
    func saveAppearance(_ preference: AppAppearancePreference)
}

struct UserDefaultsAppearanceStore: AppearancePreferenceStore {
    private let key = "spaceguard.appearance.preference.v1"

    func loadAppearance() -> AppAppearancePreference {
        guard let raw = UserDefaults.standard.string(forKey: key),
              let pref = AppAppearancePreference(rawValue: raw) else {
            return .system
        }
        return pref
    }

    func saveAppearance(_ preference: AppAppearancePreference) {
        UserDefaults.standard.set(preference.rawValue, forKey: key)
    }
}

/// SpaceGuard 1.0 清新视觉设计系统（原生 macOS 清透质感，针对白天与暗黑模式分别精调色阶与层次）。
enum SpaceGuardTheme {
    private static func adaptiveColor(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return isDark ? dark : light
        })
    }

    /// 主品牌清新薄荷青（暗黑模式下适度提亮柔化，通透不刺眼）
    static let brandTeal = adaptiveColor(
        light: NSColor(srgbRed: 0.06, green: 0.60, blue: 0.56, alpha: 1.0),
        dark: NSColor(srgbRed: 0.28, green: 0.78, blue: 0.74, alpha: 1.0)
    )
    /// 辅助晴空蓝
    static let brandSky = adaptiveColor(
        light: NSColor(srgbRed: 0.14, green: 0.50, blue: 0.88, alpha: 1.0),
        dark: NSColor(srgbRed: 0.42, green: 0.70, blue: 0.96, alpha: 1.0)
    )
    /// 柔和靛蓝（用于便携应用、偏好设置等次级标识，暗黑模式下清晰不发暗）
    static let softIndigo = adaptiveColor(
        light: NSColor(srgbRed: 0.36, green: 0.38, blue: 0.82, alpha: 1.0),
        dark: NSColor(srgbRed: 0.60, green: 0.64, blue: 0.96, alpha: 1.0)
    )
    /// 健康翠绿
    static let healthyGreen = adaptiveColor(
        light: NSColor(srgbRed: 0.12, green: 0.65, blue: 0.43, alpha: 1.0),
        dark: NSColor(srgbRed: 0.34, green: 0.80, blue: 0.58, alpha: 1.0)
    )
    /// 提醒琥珀橙
    static let warmAmber = adaptiveColor(
        light: NSColor(srgbRed: 0.88, green: 0.52, blue: 0.12, alpha: 1.0),
        dark: NSColor(srgbRed: 0.95, green: 0.68, blue: 0.32, alpha: 1.0)
    )
    /// 告警珊瑚红
    static let alertCoral = adaptiveColor(
        light: NSColor(srgbRed: 0.86, green: 0.28, blue: 0.28, alpha: 1.0),
        dark: NSColor(srgbRed: 0.94, green: 0.46, blue: 0.46, alpha: 1.0)
    )

    /// 告警珊瑚红渐变（用于危险/清理确认按钮，温润醒目不刺眼）
    static let destructiveGradient = LinearGradient(
        colors: [
            alertCoral,
            adaptiveColor(
                light: NSColor(srgbRed: 0.78, green: 0.21, blue: 0.25, alpha: 1.0),
                dark: NSColor(srgbRed: 0.86, green: 0.34, blue: 0.38, alpha: 1.0)
            )
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    /// 品牌渐变（用于主徽标、健康容量条与主按钮点缀）
    static let brandGradient = LinearGradient(
        colors: [brandTeal, brandSky],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    /// 低空间 / 告警渐变
    static let warningGradient = LinearGradient(
        colors: [warmAmber, alertCoral],
        startPoint: .leading,
        endPoint: .trailing
    )

    /// 清新页面底色：浅色模式下带极淡的云雾薄荷天光，暗黑模式下呈现沉静细腻的石墨夜空。
    static var canvasBackground: some View {
        FreshCanvasBackground()
    }

    /// 卡片与列表行表面填充色：
    /// - 浅色模式：柔白悬浮卡片；
    /// - 暗黑模式：比窗口背景轻轻抬升的柔和石墨灰（彻底避免 `.controlBackgroundColor` 造成的死黑块）。
    static let cardFill = adaptiveColor(
        light: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.92),
        dark: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.048)
    )

    /// 列表项选中态填充色（柔和低饱和薄荷雾底，避免深暗背景与高对比边框割裂）。
    static let selectedRowFill = adaptiveColor(
        light: NSColor(srgbRed: 0.06, green: 0.60, blue: 0.56, alpha: 0.10),
        dark: NSColor(srgbRed: 0.28, green: 0.78, blue: 0.74, alpha: 0.14)
    )

    /// 列表项选中态边框色（温和柔光描边）。
    static let selectedRowBorder = adaptiveColor(
        light: NSColor(srgbRed: 0.06, green: 0.60, blue: 0.56, alpha: 0.42),
        dark: NSColor(srgbRed: 0.28, green: 0.78, blue: 0.74, alpha: 0.36)
    )

    /// 细腻描边
    static let hairlineBorder = adaptiveColor(
        light: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.075),
        dark: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.085)
    )

    /// 次级内嵌块底色（用于指标小卡、搜索框等）
    static let subtleSurface = adaptiveColor(
        light: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.032),
        dark: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.045)
    )
}

private struct FreshCanvasBackground: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            Color(nsColor: .windowBackgroundColor)
            LinearGradient(
                colors: colorScheme == .dark
                    ? [
                        SpaceGuardTheme.brandTeal.opacity(0.045),
                        SpaceGuardTheme.brandSky.opacity(0.025),
                        Color.clear
                    ]
                    : [
                        SpaceGuardTheme.brandTeal.opacity(0.055),
                        SpaceGuardTheme.brandSky.opacity(0.03),
                        Color.clear
                    ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
        .ignoresSafeArea()
    }
}

/// 清新圆角悬浮卡片容器（自适应白天/黑夜模式的柔和表面层次与描边）。
struct FreshCard<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    var padding: CGFloat = 16
    var cornerRadius: CGFloat = 14
    var tint: Color? = nil
    @ViewBuilder let content: () -> Content

    var body: some View {
        let isDark = colorScheme == .dark
        content()
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                ZStack {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(SpaceGuardTheme.cardFill)
                    if let tint {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(tint.opacity(isDark ? 0.08 : 0.055))
                    }
                }
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(
                        tint?.opacity(isDark ? 0.28 : 0.26) ?? SpaceGuardTheme.hairlineBorder,
                        lineWidth: 1
                    )
            )
            .shadow(color: Color.black.opacity(isDark ? 0.14 : 0.035), radius: isDark ? 6 : 8, x: 0, y: 2)
    }
}

/// 共享的 SpaceGuard 应用品牌图标视图（使用打包内置的 128×128 `AppIconMark.png`，失败时优雅回退渐变盾牌）。
struct FreshAppIconMark: View {
    @MainActor
    private static let cachedImage: NSImage? = {
        guard let url = Bundle.module.url(forResource: "AppIconMark", withExtension: "png") else {
            return nil
        }
        return NSImage(contentsOf: url)
    }()

    var size: CGFloat = 32

    var body: some View {
        if let image = Self.cachedImage {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: size, height: size)
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                    .fill(SpaceGuardTheme.brandGradient)
                    .frame(width: size, height: size)
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: size * 0.48, weight: .semibold))
                    .foregroundStyle(.white)
            }
        }
    }
}

/// 柔和方圆形图标徽章（Squircle Icon Badge）。
struct FreshIconBadge: View {
    let systemName: String
    var color: Color = SpaceGuardTheme.brandTeal
    var size: CGFloat = 34
    var iconSize: CGFloat = 16

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: iconSize, weight: .semibold))
            .foregroundStyle(color)
            .frame(width: size, height: size)
            .background(
                color.opacity(0.13),
                in: RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
            )
    }
}

/// 胶囊状态标签。
struct FreshPillBadge: View {
    let title: String
    var color: Color = SpaceGuardTheme.brandTeal
    var systemImage: String? = nil

    var body: some View {
        HStack(spacing: 4) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 10, weight: .semibold))
            }
            Text(verbatim: title)
                .font(.caption2.weight(.semibold))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(color.opacity(0.13), in: Capsule())
        .foregroundStyle(color)
    }
}

/// 清新渐变容量进度条（支持健康青蓝与低空间珊瑚橙自动切换）。
struct FreshCapacityBar: View {
    let ratio: Double
    let isWarning: Bool
    var height: CGFloat = 10

    private var clampedRatio: Double {
        min(max(ratio, 0), 1)
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.07))
                Capsule()
                    .fill(isWarning ? SpaceGuardTheme.warningGradient : SpaceGuardTheme.brandGradient)
                    .frame(width: max(clampedRatio > 0 ? height : 0, proxy.size.width * clampedRatio))
            }
        }
        .frame(height: height)
    }
}

/// 清新数字指标小卡片。
struct FreshMetricTile: View {
    let title: String
    let value: String
    var subtitle: String? = nil
    var accent: Color = .primary
    var systemImage: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Text(verbatim: title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(verbatim: value)
                .font(.system(.title3, design: .rounded, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(accent)
            if let subtitle, !subtitle.isEmpty {
                Text(verbatim: subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            SpaceGuardTheme.subtleSurface,
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
    }
}

/// SpaceGuard 方案 A「清透渐变胶囊」按钮设计系统：
/// - `primary`：薄荷青→晴空蓝渐变胶囊 + 顶部微光内描边 + 轻度投影
/// - `destructive`：温润珊瑚红渐变胶囊（用于确认清理/彻底卸载）
/// - `softDestructive`：柔底珊瑚红胶囊（用于列表行内次级删除，克制不抢眼）
/// - `secondary`：半透明柔白/石墨胶囊 + 细腻描边，悬停泛淡薄荷青光晕
/// - `tinted`：语义色柔底胶囊（如开启权限提醒、重启生效等）
/// - `subtle`：低存在感图标/行内工具按钮，悬停浮现胶囊底色
struct FreshButtonStyle: ButtonStyle {
    enum Variant {
        case primary
        case destructive
        case softDestructive
        case secondary
        case tinted(Color)
        case subtle(Color = .secondary)
    }

    enum Size {
        case mini
        case compact
        case regular
        case large

        var horizontalPadding: CGFloat {
            switch self {
            case .mini: return 7
            case .compact: return 11
            case .regular: return 14
            case .large: return 18
            }
        }

        var verticalPadding: CGFloat {
            switch self {
            case .mini: return 4
            case .compact: return 5
            case .regular: return 6.5
            case .large: return 9
            }
        }

        var font: Font {
            switch self {
            case .mini: return .caption2.weight(.medium)
            case .compact: return .caption.weight(.medium)
            case .regular: return .callout.weight(.medium)
            case .large: return .callout.weight(.semibold)
            }
        }
    }

    let variant: Variant
    var size: Size = .regular
    var fullWidth: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        FreshButtonBody(
            configuration: configuration,
            variant: variant,
            size: size,
            fullWidth: fullWidth
        )
    }
}

private struct FreshButtonBody: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovering = false

    let configuration: ButtonStyle.Configuration
    let variant: FreshButtonStyle.Variant
    let size: FreshButtonStyle.Size
    let fullWidth: Bool

    var body: some View {
        let isDark = colorScheme == .dark
        let pressed = configuration.isPressed

        configuration.label
            .font(size.font)
            .foregroundStyle(foregroundColor(isDark: isDark))
            .padding(.horizontal, size.horizontalPadding)
            .padding(.vertical, size.verticalPadding)
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .background(backgroundView(isDark: isDark, pressed: pressed))
            .overlay(borderView(isDark: isDark))
            .shadow(
                color: shadowColor(isDark: isDark),
                radius: shadowRadius,
                x: 0,
                y: shadowYOffset
            )
            .opacity(isEnabled ? 1.0 : 0.46)
            .scaleEffect(pressed && isEnabled ? 0.97 : 1.0)
            .animation(.easeOut(duration: 0.14), value: pressed)
            .animation(.easeOut(duration: 0.14), value: isHovering)
            .contentShape(Capsule())
            .onHover { hovering in
                isHovering = hovering
            }
    }

    private func foregroundColor(isDark: Bool) -> Color {
        switch variant {
        case .primary, .destructive:
            return .white
        case .softDestructive:
            return SpaceGuardTheme.alertCoral
        case .secondary:
            return isHovering && isEnabled ? SpaceGuardTheme.brandTeal : .primary
        case let .tinted(color):
            return color
        case let .subtle(color):
            return isHovering && isEnabled ? (color == .secondary ? .primary : color) : color
        }
    }

    @ViewBuilder
    private func backgroundView(isDark: Bool, pressed: Bool) -> some View {
        switch variant {
        case .primary:
            ZStack {
                Capsule().fill(SpaceGuardTheme.brandGradient)
                if isHovering && isEnabled {
                    Capsule().fill(Color.white.opacity(isDark ? 0.12 : 0.14))
                }
                if pressed && isEnabled {
                    Capsule().fill(Color.black.opacity(0.08))
                }
            }

        case .destructive:
            ZStack {
                Capsule().fill(SpaceGuardTheme.destructiveGradient)
                if isHovering && isEnabled {
                    Capsule().fill(Color.white.opacity(0.12))
                }
                if pressed && isEnabled {
                    Capsule().fill(Color.black.opacity(0.08))
                }
            }

        case .softDestructive:
            Capsule().fill(
                SpaceGuardTheme.alertCoral.opacity(
                    pressed && isEnabled ? 0.24 : (isHovering && isEnabled ? 0.19 : (isDark ? 0.15 : 0.11))
                )
            )

        case .secondary:
            ZStack {
                Capsule().fill(
                    isDark
                        ? Color.white.opacity(isHovering && isEnabled ? 0.105 : 0.065)
                        : Color.white.opacity(isHovering && isEnabled ? 0.98 : 0.86)
                )
                if isHovering && isEnabled {
                    Capsule().fill(SpaceGuardTheme.brandTeal.opacity(isDark ? 0.10 : 0.07))
                }
            }

        case let .tinted(color):
            Capsule().fill(
                color.opacity(
                    pressed && isEnabled ? 0.24 : (isHovering && isEnabled ? 0.19 : (isDark ? 0.15 : 0.11))
                )
            )

        case let .subtle(color):
            let activeTint = (color == .secondary ? SpaceGuardTheme.brandTeal : color)
            Capsule().fill(
                isHovering && isEnabled
                    ? activeTint.opacity(isDark ? 0.18 : 0.12)
                    : Color.primary.opacity(isDark ? 0.05 : 0.035)
            )
        }
    }

    @ViewBuilder
    private func borderView(isDark: Bool) -> some View {
        switch variant {
        case .primary, .destructive:
            Capsule()
                .strokeBorder(
                    LinearGradient(
                        colors: [Color.white.opacity(isDark ? 0.28 : 0.38), Color.white.opacity(0.04)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.75
                )

        case .softDestructive:
            Capsule()
                .strokeBorder(
                    SpaceGuardTheme.alertCoral.opacity(isHovering && isEnabled ? 0.45 : 0.26),
                    lineWidth: 0.9
                )

        case .secondary:
            Capsule()
                .strokeBorder(
                    isHovering && isEnabled
                        ? SpaceGuardTheme.brandTeal.opacity(isDark ? 0.42 : 0.36)
                        : SpaceGuardTheme.hairlineBorder,
                    lineWidth: 1
                )

        case let .tinted(color):
            Capsule()
                .strokeBorder(
                    color.opacity(isHovering && isEnabled ? 0.44 : 0.25),
                    lineWidth: 0.9
                )

        case let .subtle(color):
            let activeTint = (color == .secondary ? SpaceGuardTheme.brandTeal : color)
            Capsule()
                .strokeBorder(
                    isHovering && isEnabled ? activeTint.opacity(0.30) : Color.clear,
                    lineWidth: 0.8
                )
        }
    }

    private func shadowColor(isDark: Bool) -> Color {
        guard isEnabled else { return .clear }
        switch variant {
        case .primary:
            return isDark ? Color.black.opacity(0.30) : SpaceGuardTheme.brandTeal.opacity(isHovering ? 0.32 : 0.22)
        case .destructive:
            return isDark ? Color.black.opacity(0.30) : SpaceGuardTheme.alertCoral.opacity(isHovering ? 0.30 : 0.22)
        case .secondary:
            return isDark ? Color.black.opacity(0.16) : Color.black.opacity(isHovering ? 0.06 : 0.035)
        case .softDestructive, .tinted, .subtle:
            return .clear
        }
    }

    private var shadowRadius: CGFloat {
        switch variant {
        case .primary, .destructive: return isHovering ? 7 : 5
        case .secondary: return 3
        case .softDestructive, .tinted, .subtle: return 0
        }
    }

    private var shadowYOffset: CGFloat {
        switch variant {
        case .primary, .destructive: return 2
        case .secondary: return 1
        case .softDestructive, .tinted, .subtle: return 0
        }
    }
}

extension ButtonStyle where Self == FreshButtonStyle {
    static func fresh(
        _ variant: FreshButtonStyle.Variant,
        size: FreshButtonStyle.Size = .regular,
        fullWidth: Bool = false
    ) -> FreshButtonStyle {
        FreshButtonStyle(variant: variant, size: size, fullWidth: fullWidth)
    }
}

/// SpaceGuard 统一品牌高亮拨动开关样式：
/// 避免原生 AppKit `NSSwitch` 在动态 NSColor `.tint` 或失焦暗黑模式下退化为灰轨道，
/// 开启态始终呈现通透的薄荷青→晴空蓝渐变，关闭态呈细腻柔和中性灰。
struct FreshSwitchToggleStyle: ToggleStyle {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let isOn = configuration.isOn
        let isDark = colorScheme == .dark

        HStack(spacing: 8) {
            configuration.label
            Button {
                withAnimation(.spring(response: 0.22, dampingFraction: 0.82)) {
                    configuration.isOn.toggle()
                }
            } label: {
                ZStack(alignment: isOn ? .trailing : .leading) {
                    Capsule()
                        .fill(
                            isOn
                                ? AnyShapeStyle(SpaceGuardTheme.brandGradient)
                                : AnyShapeStyle(
                                    isDark
                                        ? Color.white.opacity(0.16)
                                        : Color.black.opacity(0.14)
                                )
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(
                                    isOn
                                        ? Color.white.opacity(isDark ? 0.22 : 0.28)
                                        : (isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.08)),
                                    lineWidth: 0.8
                                )
                        )

                    Circle()
                        .fill(Color.white)
                        .shadow(color: Color.black.opacity(isDark ? 0.35 : 0.18), radius: 2, x: 0, y: 1)
                        .padding(2)
                }
                .frame(width: 34, height: 19)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .opacity(isEnabled ? 1.0 : 0.45)
        }
    }
}

extension ToggleStyle where Self == FreshSwitchToggleStyle {
    static var freshSwitch: FreshSwitchToggleStyle { FreshSwitchToggleStyle() }
}
