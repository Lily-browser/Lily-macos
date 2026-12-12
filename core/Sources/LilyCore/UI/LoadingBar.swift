import AppKit
import WebKit

/// A thin accent-colored bar along the top of a pane that tracks the page's `estimatedProgress`.
/// Driven only by KVO from the web view, so it costs nothing while no page is loading.
@MainActor
final class LoadingBarView: NSView {
    static let height: CGFloat = 2.5
    private let fill = CALayer()
    private var observations: [NSKeyValueObservation] = []
    private var progress: Double = 0

    init(webView: WKWebView) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.addSublayer(fill)
        layer?.opacity = 0
        setAccessibilityRole(.progressIndicator)
        setAccessibilityLabel("Page loading")
        updateColor()
        observations = [
            webView.observe(\.estimatedProgress, options: [.new]) { [weak self] web, _ in
                MainActor.assumeIsolated { self?.update(loading: web.isLoading, progress: web.estimatedProgress) }
            },
            webView.observe(\.isLoading, options: [.new]) { [weak self] web, _ in
                MainActor.assumeIsolated { self?.update(loading: web.isLoading, progress: web.estimatedProgress) }
            },
        ]
        if webView.isLoading { update(loading: true, progress: webView.estimatedProgress) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fill.frame = frame(for: progress)
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColor()
    }

    private func update(loading: Bool, progress newValue: Double) {
        let animate = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard let layer else { return }
        if loading {
            // A new load starts from the left; progress never runs backwards within one load.
            let restarting = layer.opacity == 0 || newValue < progress
            if restarting { setFill(0, animated: false) }
            layer.removeAnimation(forKey: "fade")
            layer.opacity = 1
            setFill(max(newValue, 0.1), animated: animate)
            setAccessibilityValue(newValue)
        } else {
            guard layer.opacity > 0 else { return }
            setFill(1, animated: animate)
            CATransaction.begin()
            CATransaction.setAnimationDuration(animate ? 0.35 : 0)
            CATransaction.setCompletionBlock { [weak self] in
                MainActor.assumeIsolated { if self?.layer?.opacity == 0 { self?.setFill(0, animated: false) } }
            }
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 1
            fade.toValue = 0
            fade.beginTime = CACurrentMediaTime() + (animate ? 0.15 : 0)
            fade.fillMode = .backwards
            layer.opacity = 0
            if animate { layer.add(fade, forKey: "fade") }
            CATransaction.commit()
        }
    }

    private func setFill(_ value: Double, animated: Bool) {
        progress = value
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(0.2)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        fill.frame = frame(for: value)
        CATransaction.commit()
    }

    private func frame(for value: Double) -> CGRect {
        CGRect(x: 0, y: 0, width: bounds.width * min(max(value, 0), 1), height: bounds.height)
    }

    private func updateColor() {
        let accent = NSColor(hex: UserDefaults.standard.string(forKey: AppearanceStyle.Key.accent) ?? AppearanceStyle.defaultAccent)
        effectiveAppearance.performAsCurrentDrawingAppearance { fill.backgroundColor = accent.cgColor }
    }
}
