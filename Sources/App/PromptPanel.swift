// PromptPanel.swift: a small floating prompt in the top-right corner ("Record this call?").
//
// NoteTaker draws this itself instead of relying on system notifications, so it
// appears whatever the notification settings are, floats over full-screen call
// windows and on every Space, and never takes keyboard focus from the call.

import AppKit

@MainActor
final class PromptPanel {
    struct Action {
        let title: String
        let handler: @MainActor () -> Void
    }

    private var panel: NSPanel?
    private var dismissTimer: Timer?
    private(set) var kind: String?
    private(set) var title: String?

    var isShowing: Bool { panel != nil }

    /// Shows a prompt, replacing any other. `kind` lets callers close only their own.
    func show(kind: String, title: String, message: String, primary: Action, secondary: Action,
              dismissAfter: TimeInterval? = nil, screen: NSScreen? = nil) {
        close()
        self.kind = kind
        self.title = title

        let width: CGFloat = 410
        let buttonWidth: CGFloat = 132
        let panel = FloatingPanel(contentRect: NSRect(x: 0, y: 0, width: width, height: 86),
                                  styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true

        let background = NSVisualEffectView()
        background.material = .popover
        background.state = .active
        background.blendingMode = .behindWindow
        background.wantsLayer = true
        background.layer?.cornerRadius = 16
        background.layer?.masksToBounds = true
        panel.contentView = background

        let icon = NSImageView(image: NSApp.applicationIconImage ?? NSImage())
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.widthAnchor.constraint(equalToConstant: 40).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 40).isActive = true

        let textWidth = width - 28 - 40 - buttonWidth - 24
        let titleLabel = NSTextField(wrappingLabelWithString: title)
        titleLabel.font = .boldSystemFont(ofSize: 13)
        titleLabel.maximumNumberOfLines = 2
        titleLabel.preferredMaxLayoutWidth = textWidth
        let messageLabel = NSTextField(wrappingLabelWithString: message)
        messageLabel.font = .systemFont(ofSize: 12)
        messageLabel.textColor = .secondaryLabelColor
        messageLabel.maximumNumberOfLines = 3
        messageLabel.preferredMaxLayoutWidth = textWidth
        let text = NSStackView(views: [titleLabel, messageLabel])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        text.widthAnchor.constraint(equalToConstant: textWidth).isActive = true

        let primaryButton = ActionButton(title: primary.title, prominent: true) { [weak self] in
            self?.close()
            primary.handler()
        }
        let secondaryButton = ActionButton(title: secondary.title, prominent: false) { [weak self] in
            self?.close()
            secondary.handler()
        }
        for button in [primaryButton, secondaryButton] {
            button.widthAnchor.constraint(equalToConstant: buttonWidth).isActive = true
            button.heightAnchor.constraint(equalToConstant: 26).isActive = true
        }
        let buttons = NSStackView(views: [primaryButton, secondaryButton])
        buttons.orientation = .vertical
        buttons.spacing = 6

        let row = NSStackView(views: [icon, text, buttons])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 12
        row.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        row.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            row.topAnchor.constraint(equalTo: background.topAnchor),
            row.bottomAnchor.constraint(equalTo: background.bottomAnchor),
            background.widthAnchor.constraint(equalToConstant: width),
        ])
        background.layoutSubtreeIfNeeded()
        let size = NSSize(width: width, height: max(86, row.fittingSize.height))

        let visible = (screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? .zero
        let origin = NSPoint(x: visible.maxX - size.width - 12, y: visible.maxY - size.height - 12)
        panel.setFrame(NSRect(origin: origin, size: size), display: false)
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            panel.animator().alphaValue = 1
        }
        // Animations stall while the display sleeps; make sure it ends up visible.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak panel] in panel?.alphaValue = 1 }
        NSSound(named: "Glass")?.play()
        self.panel = panel

        if let dismissAfter {
            dismissTimer = Timer.scheduledTimer(withTimeInterval: dismissAfter, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.close() }
            }
        }
    }

    /// Closes the prompt; with `kind`, only if it's that kind.
    func close(kind: String? = nil) {
        guard let panel, kind == nil || kind == self.kind else { return }
        dismissTimer?.invalidate()
        dismissTimer = nil
        self.panel = nil
        self.kind = nil
        self.title = nil
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.15
            panel.animator().alphaValue = 0
        }
        // Don't rely on the animation finishing (it stalls while the display sleeps).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { panel.orderOut(nil) }
    }
}

extension PromptPanel {
    /// The prompt's button with this title (for the call-flow self-test, which clicks it).
    func button(titled title: String) -> NSButton? {
        panel?.contentView.flatMap { findButton(titled: title, in: $0) }
    }
}

/// The first button in `view`'s subtree with this title.
func findButton(titled title: String, in view: NSView) -> NSButton? {
    if let button = view as? NSButton, button.attributedTitle.string == title { return button }
    for subview in view.subviews {
        if let found = findButton(titled: title, in: subview) { return found }
    }
    return nil
}

/// Never becomes key, so it can't take typing away from the call window.
final class FloatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// A rounded button that runs a closure and works on the first click in an
/// inactive panel. Drawn by hand: a panel that never becomes key would otherwise
/// show every button grey, and the main choice should stand out.
final class ActionButton: NSButton {
    private var handler: (() -> Void)?
    private var prominent = false

    convenience init(title: String, prominent: Bool, handler: @escaping () -> Void) {
        self.init(frame: .zero)
        self.handler = handler
        self.prominent = prominent
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 7
        attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: prominent ? .semibold : .regular),
            .foregroundColor: prominent ? NSColor.white : NSColor.labelColor,
        ])
        setAccessibilityLabel(title)
        target = self
        action = #selector(run)
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        let pressed = isHighlighted
        let color: NSColor = prominent
            ? (pressed ? .controlAccentColor.blended(withFraction: 0.2, of: .black) ?? .controlAccentColor : .controlAccentColor)
            : (pressed ? .labelColor.withAlphaComponent(0.2) : .labelColor.withAlphaComponent(0.1))
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = color.cgColor
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    @objc private func run() { handler?() }
}
