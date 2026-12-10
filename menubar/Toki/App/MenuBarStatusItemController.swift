import AppKit

enum MenuBarStatusItemMetrics {
    static let staticIconPointSize = NSSize(width: 20, height: 20)
    static let animationIconPointSize = NSSize(width: 22, height: 22)
    static let animationCropPixelSize = NSSize(width: 24, height: 24)
}

func preparedMenuBarImage(_ image: NSImage) -> NSImage {
    let preparedImage = (image.copy() as? NSImage) ?? image
    preparedImage.size = MenuBarStatusItemMetrics.staticIconPointSize
    preparedImage.isTemplate = true
    return preparedImage
}

func menuBarAnimationCropRect(for pixelSize: NSSize) -> NSRect {
    let cropSize = NSSize(
        width: min(pixelSize.width, MenuBarStatusItemMetrics.animationCropPixelSize.width),
        height: min(pixelSize.height, MenuBarStatusItemMetrics.animationCropPixelSize.height))
    return NSRect(
        x: ((pixelSize.width - cropSize.width) / 2).rounded(.down),
        y: ((pixelSize.height - cropSize.height) / 2).rounded(.down),
        width: cropSize.width,
        height: cropSize.height)
}

func preparedMenuBarAnimationFrame(_ image: NSImage) -> NSImage {
    var proposedRect = NSRect(origin: .zero, size: image.size)
    guard let sourceImage = image.cgImage(
        forProposedRect: &proposedRect,
        context: nil,
        hints: nil) else {
        return preparedMenuBarImage(image)
    }

    let pixelSize = NSSize(
        width: CGFloat(sourceImage.width),
        height: CGFloat(sourceImage.height))
    guard let croppedImage = sourceImage.cropping(
        to: menuBarAnimationCropRect(for: pixelSize)) else {
        return preparedMenuBarImage(image)
    }

    let preparedImage = NSImage(
        cgImage: croppedImage,
        size: MenuBarStatusItemMetrics.animationIconPointSize)
    preparedImage.isTemplate = true
    return preparedImage
}

@MainActor
final class MenuBarStatusItemController {
    private(set) var statusItem: NSStatusItem?

    private var runFrames: [NSImage] = []
    private var runFrameMasks: [CGImage] = []
    private(set) var runnerSurface: MenuBarRunnerSurface?
    private var staticIcon: NSImage?
    private var animationTimer: Timer?
    private var animationLifecycle = RabbitRunAnimationLifecycle()
    private var animationFrameInterval = RabbitRunAnimationSpeed.defaultFrameInterval
    /// Interval the activity state asks for; nil while idle.
    private var requestedFrameInterval: TimeInterval?
    private var hiddenReasons: Set<MenuBarHiddenReason> = []
    private var visibilityObservers: [(center: NotificationCenter, token: NSObjectProtocol)] = []

    var button: NSStatusBarButton? {
        statusItem?.button
    }

    var isAnimating: Bool {
        animationTimer != nil
    }

    func setup(target: AnyObject, action: Selector) {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem = item
        staticIcon = NSImage(named: "MenuBarIcon").map(preparedMenuBarImage)
        item.button?.image = staticIcon
        item.button?.imagePosition = .imageOnly
        item.button?.imageScaling = .scaleNone
        item.button?.action = action
        item.button?.target = target
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        item.button?.toolTip = "Toki"
        runnerSurface = item.button.map { MenuBarRunnerSurface(button: $0) }
        loadRunFrames()
        observeMenuBarVisibility()
    }

    /// Renders an optional compact summary (e.g. today's cost) next to the
    /// icon and refreshes the hover tooltip.
    func applySummary(title: String?, toolTip: String?) {
        guard let button else { return }
        if let title, !title.isEmpty {
            button.title = " \(title)"
            button.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            button.imagePosition = .imageLeading
            statusItem?.length = NSStatusItem.variableLength
        } else {
            button.title = ""
            button.font = nil
            button.imagePosition = .imageOnly
            statusItem?.length = NSStatusItem.squareLength
        }
        button.toolTip = toolTip ?? "Toki"
        if isAnimating {
            runnerSurface?.layout()
        }
    }

    /// Presents a context menu anchored to the status item. The menu is
    /// detached immediately afterwards so plain clicks keep toggling the
    /// panel.
    func showContextMenu(_ menu: NSMenu) {
        guard let statusItem else { return }
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    func applyActivityState(isActive: Bool, tokenVelocity: Double) {
        requestedFrameInterval = isActive
            ? RabbitRunAnimationSpeed.frameInterval(tokensPerSecond: tokenVelocity)
            : nil
        syncAnimation()
    }

    func stop() {
        requestedFrameInterval = nil
        stopAnimation()
        runnerSurface?.invalidate()
        runnerSurface = nil
        for observer in visibilityObservers {
            observer.center.removeObserver(observer.token)
        }
        visibilityObservers = []
    }
}

/// Why nobody can see the menu bar; the rabbit only runs while this set is empty.
private enum MenuBarHiddenReason: CaseIterable {
    case screensAsleep
    case screenLocked
    case sessionInactive

    var notificationCenter: NotificationCenter {
        switch self {
        case .screenLocked: DistributedNotificationCenter.default()
        case .screensAsleep, .sessionInactive: NSWorkspace.shared.notificationCenter
        }
    }

    var hiddenNotification: Notification.Name {
        switch self {
        case .screensAsleep: NSWorkspace.screensDidSleepNotification
        case .screenLocked: Notification.Name("com.apple.screenIsLocked")
        case .sessionInactive: NSWorkspace.sessionDidResignActiveNotification
        }
    }

    var visibleNotification: Notification.Name {
        switch self {
        case .screensAsleep: NSWorkspace.screensDidWakeNotification
        case .screenLocked: Notification.Name("com.apple.screenIsUnlocked")
        case .sessionInactive: NSWorkspace.sessionDidBecomeActiveNotification
        }
    }
}

private extension MenuBarStatusItemController {
    func syncAnimation() {
        guard let frameInterval = requestedFrameInterval, hiddenReasons.isEmpty else {
            if isAnimating { stopAnimation() }
            return
        }
        if isAnimating {
            updateAnimationSpeed(frameInterval: frameInterval)
        } else {
            startAnimation(frameInterval: frameInterval)
        }
    }

    func observeMenuBarVisibility() {
        visibilityObservers = MenuBarHiddenReason.allCases.flatMap { reason in
            [(reason.hiddenNotification, true), (reason.visibleNotification, false)].map { name, isHidden in
                let center = reason.notificationCenter
                let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.setMenuBar(hidden: isHidden, reason: reason)
                    }
                }
                return (center, token)
            }
        }
    }

    func setMenuBar(hidden: Bool, reason: MenuBarHiddenReason) {
        if hidden {
            hiddenReasons.insert(reason)
        } else {
            hiddenReasons.remove(reason)
        }
        syncAnimation()
    }

    func loadRunFrames() {
        runFrames = (0...).lazy
            .map { String(format: "rabbit_run_%02d", $0) }
            .prefix(while: { Bundle.main.url(forResource: $0, withExtension: "png") != nil })
            .compactMap { name -> NSImage? in
                guard let url = Bundle.main.url(forResource: name, withExtension: "png"),
                      let image = NSImage(contentsOf: url) else { return nil }
                return preparedMenuBarAnimationFrame(image)
            }
        runFrameMasks = runFrames.compactMap { frame in
            var proposedRect = NSRect(origin: .zero, size: frame.size)
            return frame.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil)
        }
    }

    /// Sets the button image once; frames then advance only in the runner layer.
    func startAnimation(frameInterval: TimeInterval) {
        guard let firstFrame = runFrames.first else { return }
        button?.image = firstFrame
        runnerSurface?.show(frames: runFrameMasks)
        scheduleFrameTimer(frameInterval: frameInterval)
    }

    func scheduleFrameTimer(frameInterval: TimeInterval) {
        animationFrameInterval = frameInterval
        let animationGeneration = animationLifecycle.start()
        let timer = Timer(
            timeInterval: frameInterval,
            repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self,
                          animationLifecycle.shouldApplyFrame(for: animationGeneration) else { return }
                    runnerSurface?.advanceFrame()
                }
            }
        RunLoop.main.add(timer, forMode: .common)
        animationTimer = timer
    }

    func stopAnimation() {
        animationTimer?.invalidate()
        animationTimer = nil
        animationLifecycle.stop()
        runnerSurface?.hide()
        button?.image = staticIcon
    }

    func updateAnimationSpeed(frameInterval: TimeInterval) {
        guard isAnimating,
              abs(animationFrameInterval - frameInterval) >= RabbitRunAnimationSpeed.changeThreshold else {
            return
        }

        animationTimer?.invalidate()
        animationTimer = nil
        scheduleFrameTimer(frameInterval: frameInterval)
    }
}

struct RabbitRunAnimationLifecycle {
    private var activeGeneration: UInt?
    private var nextGeneration: UInt = 0

    mutating func start() -> UInt {
        nextGeneration &+= 1
        activeGeneration = nextGeneration
        return nextGeneration
    }

    mutating func stop() {
        activeGeneration = nil
    }

    func shouldApplyFrame(for generation: UInt) -> Bool {
        activeGeneration == generation
    }
}

enum RabbitRunAnimationSpeed {
    static let defaultFrameInterval: TimeInterval = 1.0 / 8.0
    static let changeThreshold: TimeInterval = 0.006

    private static let speedBands: [(tokensPerSecond: Double, frameInterval: TimeInterval)] = [
        (0, 1.0 / 8.0),
        (20, 1.0 / 12.0),
        (40, 1.0 / 16.0),
        (60, 1.0 / 20.0),
        (80, 1.0 / 24.0),
    ]

    static func frameInterval(tokensPerSecond: Double) -> TimeInterval {
        guard tokensPerSecond > 0 else { return defaultFrameInterval }
        guard let firstBand = speedBands.first,
              let lastBand = speedBands.last else { return defaultFrameInterval }
        guard tokensPerSecond < lastBand.tokensPerSecond else { return lastBand.frameInterval }

        var lowerBand = firstBand
        for upperBand in speedBands.dropFirst() {
            if tokensPerSecond <= upperBand.tokensPerSecond {
                let normalizedVelocity = (tokensPerSecond - lowerBand.tokensPerSecond)
                    / (upperBand.tokensPerSecond - lowerBand.tokensPerSecond)
                return lowerBand.frameInterval
                    + (upperBand.frameInterval - lowerBand.frameInterval) * normalizedVelocity
            }
            lowerBand = upperBand
        }

        return lastBand.frameInterval
    }
}
