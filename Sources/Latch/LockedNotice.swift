import AppKit
import LatchCore

/// The small message that appears for a moment when someone touches a locked Mac. It never takes
/// focus or clicks, so the app in front keeps the keyboard for software input.
@MainActor
final class LockedNotice: LockNoticing {
    private var panel: NSPanel?
    private let label = NSTextField(labelWithString: "")
    private var hideWork: DispatchWorkItem?
    /// A warning stays up until cleared; short messages don't replace it.
    private var warning: String?

    func show(_ text: String) {
        guard warning == nil else { return }
        present(text, fades: true)
    }

    func showWarning(_ text: String) {
        warning = text
        present(text, fades: false)
    }

    func clearWarning() {
        guard warning != nil else { return }
        warning = nil
        hide()
    }

    private func present(_ text: String, fades: Bool) {
        let panel = self.panel ?? makePanel()
        self.panel = panel
        // On the screen with the pointer, low and centred, like the volume HUD.
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? .zero
        let size = Self.layout(label, text, screenWidth: visible.width)
        if screen != nil {
            panel.setFrame(CGRect(x: visible.midX - size.width / 2, y: visible.minY + visible.height * 0.14,
                                  width: size.width, height: size.height), display: false)
        }
        label.frame.origin = CGPoint(x: Self.padding.width, y: Self.padding.height)
        // Through the animator, so a fade still running is replaced rather than finishing at 0.
        NSAnimationContext.runAnimationGroup { $0.duration = 0; panel.animator().alphaValue = 1 }
        panel.orderFrontRegardless()

        hideWork?.cancel()
        hideWork = nil
        guard fades else { return }
        let work = DispatchWorkItem { [weak self] in self?.fadeOut() }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + LockTiming.noticeDuration, execute: work)
    }

    func hide() {
        hideWork?.cancel()
        hideWork = nil
        panel?.orderOut(nil)
    }

    private func fadeOut() {
        guard let panel else { return }
        hideWork = nil
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.3; panel.animator().alphaValue = 0 }) {
            MainActor.assumeIsolated { [weak self] in
                // A touch or a warning during the fade showed it again: leave it up.
                guard let self, self.hideWork == nil, self.warning == nil else { return }
                panel.orderOut(nil)
            }
        }
    }

    static let font = NSFont.systemFont(ofSize: 15, weight: .medium)
    /// Space around the text, each side: horizontal, vertical.
    static let padding = CGSize(width: 20, height: 11)
    /// Kept clear at each side of the screen.
    static let screenMargin: CGFloat = 24

    /// Sets `label` to `text`, on one line if it fits the screen, otherwise wrapped to its width so
    /// nothing is cut off (small screens, long app names). Returns the panel's size.
    static func layout(_ label: NSTextField, _ text: String, screenWidth: CGFloat) -> CGSize {
        label.font = font
        label.stringValue = text
        label.maximumNumberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        let widest = max(120, (screenWidth > 0 ? screenWidth : 10_000) - 2 * (screenMargin + padding.width))
        label.preferredMaxLayoutWidth = widest
        let fit = label.sizeThatFits(NSSize(width: widest, height: .greatestFiniteMagnitude))
        label.setFrameSize(NSSize(width: min(ceil(fit.width), widest), height: ceil(fit.height)))
        return CGSize(width: label.frame.width + 2 * padding.width, height: label.frame.height + 2 * padding.height)
    }

    private func makePanel() -> NSPanel {
        let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.ignoresMouseEvents = true
        p.level = .screenSaver
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.isReleasedWhenClosed = false
        let effect = NSVisualEffectView()
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 12
        effect.layer?.masksToBounds = true
        effect.autoresizingMask = [.width, .height]
        label.font = Self.font
        label.textColor = .labelColor
        effect.addSubview(label)
        p.contentView = effect
        return p
    }
}
