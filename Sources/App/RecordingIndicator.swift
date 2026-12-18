// RecordingIndicator.swift: a small floating "● Recording 12:34 · Stop & Summarize"
// panel, shown only while the menu bar icon is hidden because the menu bar is full,
// so a recording can always be seen and stopped. Draggable; never takes focus.

import AppKit

@MainActor
final class RecordingIndicator {
    enum Content: Equatable {
        case recording(elapsed: String)  // with a Stop & Summarize button
        case working(String)             // "Saving the recording…", "Making notes · 45%"
    }

    private var panel: NSPanel?
    private var titleLabel: NSTextField?
    private var showsButton = false
    private var onStop: (() -> Void)?

    var isShowing: Bool { panel != nil }

    func show(_ content: Content, screen: NSScreen?, onStop: @escaping () -> Void) {
        self.onStop = onStop
        let wantsButton: Bool
        let title: String
        switch content {
        case .recording(let elapsed): wantsButton = true; title = "Recording · \(elapsed)"
        case .working(let status): wantsButton = false; title = status
        }
        if let panel, let titleLabel, wantsButton == showsButton {
            titleLabel.stringValue = title  // update in place; keeps a position the user dragged it to
            panel.orderFrontRegardless()
            return
        }
        close()
        build(title: title, button: wantsButton, screen: screen)
    }

    func close() {
        panel?.orderOut(nil)
        panel = nil
        titleLabel = nil
    }

    /// The Stop & Summarize button (for the call-flow self-test, which clicks it).
    var stopButton: NSButton? {
        panel?.contentView.flatMap { findButton(titled: "Stop & Summarize", in: $0) }
    }

    private func build(title: String, button: Bool, screen: NSScreen?) {
        let width: CGFloat = button ? 360 : 260
        let panel = FloatingPanel(contentRect: NSRect(x: 0, y: 0, width: width, height: 58),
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
        background.layer?.cornerRadius = 14
        background.layer?.masksToBounds = true
        panel.contentView = background

        let dot = NSImageView(image: NSImage(systemSymbolName: button ? "record.circle.fill" : "waveform",
                                             accessibilityDescription: nil) ?? NSImage())
        dot.contentTintColor = button ? .systemRed : .secondaryLabelColor
        dot.symbolConfiguration = .init(pointSize: 18, weight: .regular)

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        let hint = NSTextField(labelWithString: "Menu bar full: NoteTaker's icon is hidden")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        let text = NSStackView(views: [titleLabel, hint])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1

        var views: [NSView] = [dot, text]
        if button {
            let stop = ActionButton(title: "Stop & Summarize", prominent: true) { [weak self] in self?.onStop?() }
            stop.widthAnchor.constraint(equalToConstant: 132).isActive = true
            stop.heightAnchor.constraint(equalToConstant: 26).isActive = true
            views.append(stop)
        }
        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 12)
        row.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            row.topAnchor.constraint(equalTo: background.topAnchor),
            row.bottomAnchor.constraint(equalTo: background.bottomAnchor),
        ])
        background.layoutSubtreeIfNeeded()
        let size = NSSize(width: max(width, row.fittingSize.width), height: max(52, row.fittingSize.height))
        let visible = (screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? .zero
        panel.setFrame(NSRect(x: visible.maxX - size.width - 12, y: visible.maxY - size.height - 12,
                              width: size.width, height: size.height), display: false)
        panel.orderFrontRegardless()
        self.panel = panel
        self.titleLabel = titleLabel
        self.showsButton = button
    }
}
