import AppKit
import SwiftUI

/// 原生 AppKit 可拖拽应用图标视图：
/// 使用 `NSDraggingSource` 向系统粘贴板写入真实的 `NSURL`（`public.file-url`），
/// 让用户可以直接按住 SpaceGuard 图标拖入「系统设置 → 隐私与安全性 → 完全磁盘访问权限」列表。
struct DraggableAppBundleIconView: NSViewRepresentable {
    let appURL: URL
    let iconSize: CGFloat

    init(
        appURL: URL = Bundle.main.bundleURL,
        iconSize: CGFloat = 64
    ) {
        self.appURL = appURL
        self.iconSize = iconSize
    }

    func makeNSView(context: Context) -> DraggableAppIconNSView {
        let view = DraggableAppIconNSView(appURL: appURL, iconSize: iconSize)
        return view
    }

    func updateNSView(_ nsView: DraggableAppIconNSView, context: Context) {
        nsView.update(appURL: appURL, iconSize: iconSize)
    }
}

final class DraggableAppIconNSView: NSView, NSDraggingSource {
    private var appURL: URL
    private var iconSize: CGFloat
    private let imageView = NSImageView()
    private var mouseDownPoint: NSPoint?
    private var isDraggingNow = false

    init(appURL: URL, iconSize: CGFloat) {
        self.appURL = appURL
        self.iconSize = iconSize
        super.init(frame: NSRect(x: 0, y: 0, width: iconSize, height: iconSize))
        setupImageView()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        return nil
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: iconSize, height: iconSize)
    }

    func update(appURL: URL, iconSize: CGFloat) {
        self.appURL = appURL
        self.iconSize = iconSize
        imageView.image = Self.iconImage(for: appURL, size: iconSize)
        invalidateIntrinsicContentSize()
    }

    private func setupImageView() {
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.isEditable = false
        imageView.unregisterDraggedTypes()
        imageView.image = Self.iconImage(for: appURL, size: iconSize)
        addSubview(imageView)
        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: trailingAnchor),
            imageView.topAnchor.constraint(equalTo: topAnchor),
            imageView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    private static func iconImage(for appURL: URL, size: CGFloat) -> NSImage {
        let icon = NSWorkspace.shared.icon(forFile: appURL.path)
        let copy = (icon.copy() as? NSImage) ?? icon
        copy.size = NSSize(width: size, height: size)
        return copy
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: isDraggingNow ? .closedHand : .openHand)
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownPoint = convert(event.locationInWindow, from: nil)
    }

    override func mouseDragged(with event: NSEvent) {
        guard !isDraggingNow else { return }
        let current = convert(event.locationInWindow, from: nil)
        if let start = mouseDownPoint {
            let dx = current.x - start.x
            let dy = current.y - start.y
            guard (dx * dx + dy * dy) >= 9 else { return }
        }
        isDraggingNow = true
        window?.invalidateCursorRects(for: self)

        // 系统设置 -> 完全磁盘访问权限列表接收 Finder 标准文件 URL（NSURL pasteboardWriter）。
        let draggingItem = NSDraggingItem(pasteboardWriter: appURL as NSURL)
        let dragImage = Self.iconImage(for: appURL, size: iconSize)
        draggingItem.setDraggingFrame(bounds, contents: dragImage)
        let session = beginDraggingSession(with: [draggingItem], event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = true
    }

    override func mouseUp(with event: NSEvent) {
        mouseDownPoint = nil
        isDraggingNow = false
        window?.invalidateCursorRects(for: self)
    }

    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        context == .outsideApplication ? .copy : .generic
    }

    func draggingSession(
        _ session: NSDraggingSession,
        endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        mouseDownPoint = nil
        isDraggingNow = false
        window?.invalidateCursorRects(for: self)
    }
}

/// 置顶悬浮的完全磁盘访问权限引导面板视图（参照 ChatGPT / DaisyDisk 交互体验：
/// 打开系统设置后依然浮在屏幕最上层，可直接把 SpaceGuard 图标拖进系统设置列表，并实时自动轮询授权状态）。
struct FDAFloatingGuideContentView: View {
    let fdaChecker: FDAChecker
    let localization: LocalizationController
    let appURL: URL
    let onOpenSettings: () -> Void
    let onRevealInFinder: () -> Void
    let onRelaunchApp: () -> Void
    let onDismiss: () -> Void

    private var isEnglish: Bool {
        localization.effectiveLocaleIdentifier.hasPrefix("en")
    }

    private var isGranted: Bool {
        fdaChecker.status == .granted
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            headerSection

            if isGranted {
                grantedSuccessView
            } else {
                draggableCardSection
                stepsSection
                actionButtonsSection
            }
        }
        .padding(22)
        .frame(width: 416)
        .background(
            ZStack {
                Color(nsColor: .windowBackgroundColor)
                LinearGradient(
                    colors: [
                        (isGranted ? SpaceGuardTheme.healthyGreen : SpaceGuardTheme.brandTeal).opacity(0.08),
                        SpaceGuardTheme.brandSky.opacity(0.04),
                        Color.clear
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }
        )
    }

    private var headerSection: some View {
        HStack(alignment: .center, spacing: 12) {
            FreshIconBadge(
                systemName: isGranted ? "checkmark.shield.fill" : "lock.shield.fill",
                color: isGranted ? SpaceGuardTheme.healthyGreen : SpaceGuardTheme.brandTeal,
                size: 42,
                iconSize: 20
            )

            VStack(alignment: .leading, spacing: 3) {
                Text(isGranted
                     ? word("已获得完全磁盘访问权限", "Full Disk Access Granted")
                     : word("开启「完全磁盘访问权限」", "Enable Full Disk Access"))
                    .font(.system(.headline, design: .rounded, weight: .bold))
                Text(isGranted
                     ? word("SpaceGuard 现在可以完整扫描磁盘暴增目录与应用缓存。",
                            "SpaceGuard can now scan growing folders and app caches with full coverage.")
                     : word("授权后即可完整扫描受保护目录、精准捕获暴增文件夹并彻底清理缓存。",
                            "Required to monitor protected folders, catch space bursts, and clean all app caches."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
    }

    private var grantedSuccessView: some View {
        VStack(spacing: 12) {
            FreshCard(padding: 13, cornerRadius: 12, tint: SpaceGuardTheme.healthyGreen) {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(SpaceGuardTheme.healthyGreen)
                    Text(word("系统授权已生效，即将自动关闭此引导窗…", "Permission is active. Closing automatically…"))
                        .font(.callout.weight(.medium))
                }
            }

            HStack {
                Spacer()
                Button(word("开始使用 SpaceGuard", "Start Using SpaceGuard"), action: onDismiss)
                    .buttonStyle(.borderedProminent)
                    .tint(SpaceGuardTheme.brandTeal)
            }
        }
    }

    private var draggableCardSection: some View {
        FreshCard(padding: 14, cornerRadius: 14, tint: SpaceGuardTheme.brandTeal) {
            HStack(spacing: 14) {
                DraggableAppBundleIconView(appURL: appURL, iconSize: 56)
                    .frame(width: 56, height: 56)
                    .padding(9)
                    .background(SpaceGuardTheme.cardFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [5, 3]))
                            .foregroundStyle(SpaceGuardTheme.brandTeal.opacity(0.65))
                    )
                    .shadow(color: SpaceGuardTheme.brandTeal.opacity(0.14), radius: 6, x: 0, y: 2)
                    .help(word("按住图标直接拖入系统设置窗口", "Drag this icon directly into System Settings"))

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 5) {
                        Image(systemName: "hand.draw.fill")
                            .font(.caption)
                            .foregroundStyle(SpaceGuardTheme.brandTeal)
                        Text(word("按住左侧图标，拖入系统设置", "Drag icon into System Settings"))
                            .font(.subheadline.weight(.semibold))
                    }
                    Text(word("点击下方打开系统设置后，本窗会保持置顶。直接拖进右侧列表即可；若列表中已有 SpaceGuard，直接打开开关。",
                              "This panel floats on top when System Settings opens. Drag the icon into the list, or toggle SpaceGuard on."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var stepsSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            stepRow("1", word("点击「打开系统设置」直达完全磁盘访问权限", "Click \"Open Full Disk Access Settings\" below"))
            stepRow("2", word("将上方 SpaceGuard 图标拖入列表（或直接拨开开关）", "Drag the SpaceGuard icon into the list (or toggle it ON)"))
            stepRow("3", word("若系统弹窗提示「退出并重新打开」，点击同意即可生效", "If macOS prompts \"Quit & Reopen\", accept to apply"))
        }
        .padding(.horizontal, 2)
    }

    private func stepRow(_ number: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 9) {
            Text(number)
                .font(.caption2.bold().monospacedDigit())
                .frame(width: 19, height: 19)
                .background(SpaceGuardTheme.brandTeal.opacity(0.15), in: Circle())
                .foregroundStyle(SpaceGuardTheme.brandTeal)
            Text(verbatim: text)
                .font(.caption)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var actionButtonsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button(action: onOpenSettings) {
                HStack(spacing: 6) {
                    Image(systemName: "gearshape.fill")
                    Text(word("打开系统设置（完全磁盘访问权限）", "Open Full Disk Access Settings"))
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(SpaceGuardTheme.brandTeal)
            .controlSize(.large)

            HStack(spacing: 8) {
                Button(word("在访达中定位", "Reveal .app"), action: onRevealInFinder)
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                if appURL.pathExtension == "app" {
                    Button(word("重启以生效", "Relaunch App"), action: onRelaunchApp)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }

                Spacer()

                Button(word("稍后再说", "Later"), action: onDismiss)
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text(word("正在实时检测授权状态，开启后将自动识别…", "Watching permission status automatically…"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func word(_ zh: String, _ en: String) -> String {
        isEnglish ? en : zh
    }
}

/// 置顶悬浮完全磁盘访问权限引导窗控制器：
/// - 使用 `NSPanel`（`.floating` + `hidesOnDeactivate = false`），切到「系统设置」时始终悬浮在上方不消失；
/// - 面板打开期间每秒自动检测 FDA 权限，一旦授权成功自动切绿并在短暂停留后收起。
@MainActor
final class FDAFloatingGuideWindowController: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    private var pollingTask: Task<Void, Never>?
    private var autoCloseTask: Task<Void, Never>?

    var isVisible: Bool {
        panel?.isVisible ?? false
    }

    /// 弹出置顶引导浮窗；若 `openSettingsImmediately` 为 `true` 同时直达系统设置。
    func show(
        fdaChecker: FDAChecker,
        localization: LocalizationController,
        appURL: URL = Bundle.main.bundleURL,
        openSettingsImmediately: Bool = false
    ) {
        fdaChecker.refresh()

        let content = FDAFloatingGuideContentView(
            fdaChecker: fdaChecker,
            localization: localization,
            appURL: appURL,
            onOpenSettings: {
                fdaChecker.refresh()
                fdaChecker.openSystemSettings()
            },
            onRevealInFinder: {
                NSWorkspace.shared.activateFileViewerSelecting([appURL])
            },
            onRelaunchApp: {
                Self.relaunchApplication(at: appURL)
            },
            onDismiss: { [weak self] in
                self?.close()
            }
        )

        if let existing = panel {
            existing.contentView = NSHostingView(rootView: content)
            existing.orderFrontRegardless()
        } else {
            let newPanel = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 400, height: 390),
                styleMask: [.titled, .closable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            newPanel.isFloatingPanel = true
            newPanel.level = .floating
            newPanel.hidesOnDeactivate = false
            newPanel.isMovableByWindowBackground = true
            newPanel.titlebarAppearsTransparent = true
            newPanel.titleVisibility = .hidden
            newPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            newPanel.isReleasedWhenClosed = false
            newPanel.delegate = self

            let hosting = NSHostingView(rootView: content)
            let fitting = hosting.fittingSize
            let targetSize = NSSize(width: 400, height: max(360, fitting.height))
            newPanel.setContentSize(targetSize)
            newPanel.contentView = hosting
            Self.positionOnRightEdge(newPanel)
            newPanel.orderFrontRegardless()
            self.panel = newPanel
        }

        startPolling(fdaChecker: fdaChecker)

        if openSettingsImmediately {
            fdaChecker.openSystemSettings()
        }
    }

    func close() {
        pollingTask?.cancel()
        pollingTask = nil
        autoCloseTask?.cancel()
        autoCloseTask = nil
        panel?.close()
        panel = nil
    }

    func windowWillClose(_ notification: Notification) {
        pollingTask?.cancel()
        pollingTask = nil
        autoCloseTask?.cancel()
        autoCloseTask = nil
        panel = nil
    }

    private func startPolling(fdaChecker: FDAChecker) {
        pollingTask?.cancel()
        autoCloseTask?.cancel()
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                fdaChecker.refresh()
                if fdaChecker.status == .granted {
                    self?.scheduleAutoClose()
                    break
                }
                do {
                    try await Task.sleep(for: .seconds(1))
                } catch {
                    break
                }
            }
        }
    }

    private func scheduleAutoClose() {
        autoCloseTask?.cancel()
        autoCloseTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(1600))
            } catch {
                return
            }
            self?.close()
        }
    }

    /// 将浮窗停靠在屏幕偏右区域，避免遮挡居中打开的「系统设置」窗口，方便直接拖拽图标。
    private static func positionOnRightEdge(_ panel: NSPanel) {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
            panel.center()
            return
        }
        let visible = screen.visibleFrame
        let size = panel.frame.size
        let x = visible.maxX - size.width - 36
        let y = visible.midY - size.height / 2 + 40
        panel.setFrameOrigin(NSPoint(x: max(visible.minX + 20, x), y: max(visible.minY + 20, y)))
    }

    /// 退出当前实例并重新打开同一个 `.app` 包（用于系统设置开启 FDA 后提示重启时一键生效）。
    private static func relaunchApplication(at appURL: URL) {
        guard appURL.pathExtension == "app" else { return }
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: appURL, configuration: config) { _, _ in
            Task { @MainActor in
                NSApplication.shared.terminate(nil)
            }
        }
    }
}
