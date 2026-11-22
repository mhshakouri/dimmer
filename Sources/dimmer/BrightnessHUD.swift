import AppKit

final class BrightnessHUD {
    private let panel: NSPanel
    private let bar = LevelBar(frame: NSRect(x: 28, y: 36, width: 132, height: 8))
    private var generation = 0

    init() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 188, height: 188),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .screenSaver
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]

        let background = NSVisualEffectView(frame: panel.contentView?.bounds ?? .zero)
        background.material = .hudWindow
        background.blendingMode = .behindWindow
        background.state = .active
        background.appearance = NSAppearance(named: .darkAqua)
        background.autoresizingMask = [.width, .height]
        background.wantsLayer = true
        background.layer?.cornerRadius = 28
        background.layer?.masksToBounds = true

        let icon = NSImageView(frame: NSRect(x: 54, y: 72, width: 80, height: 72))
        let symbol = NSImage(systemSymbolName: "sun.max.fill", accessibilityDescription: nil)
        icon.image = symbol?.withSymbolConfiguration(.init(pointSize: 52, weight: .light))
        icon.contentTintColor = .white
        icon.imageScaling = .scaleProportionallyUpOrDown

        background.addSubview(icon)
        background.addSubview(bar)
        panel.contentView = background
    }

    func show(fraction: Double, on screen: NSScreen) {
        generation += 1
        let token = generation
        bar.fraction = CGFloat(min(1, max(0, fraction)))
        let size = panel.frame.size
        let frame = screen.frame
        let origin = NSPoint(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2)
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        panel.alphaValue = 1
        panel.orderFrontRegardless()

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self, self.generation == token else { return }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                self.panel.animator().alphaValue = 0
            } completionHandler: { [weak self] in
                guard let self, self.generation == token else { return }
                self.panel.orderOut(nil)
            }
        }
    }
}

final class LevelBar: NSView {
    var fraction: CGFloat = 0 {
        didSet { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        let radius = bounds.height / 2
        NSColor.white.withAlphaComponent(0.28).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        let clamped = min(1, max(0, fraction))
        if clamped <= 0 { return }
        var fill = bounds
        fill.size.width = min(bounds.width, max(bounds.height, bounds.width * clamped))
        NSColor.white.setFill()
        NSBezierPath(roundedRect: fill, xRadius: radius, yRadius: radius).fill()
    }
}
