import AppKit
import InstanceMCPCore

/// Displays installer migration notes (`#285`, `#283`) once on first GUI launch after an upgrade,
/// and can be reopened anytime from the menu bar while notes exist.
@MainActor
final class MigrationNotesWindowController: NSWindowController, NSWindowDelegate {
    private let store: MigrationNotesStore
    private let onOpenLog: (() -> Void)?
    private var onDismiss: (() -> Void)?
    private var bundle: MigrationNotesBundle?

    private let titleLabel = NSTextField(wrappingLabelWithString: MigrationNotesPresentation.headerTitle)
    private let subtitleLabel = NSTextField(wrappingLabelWithString: "")
    private let scrollView = NSScrollView()
    private let cardsStack = NSStackView()
    private let openLogButton = NSButton(title: "Open Log", target: nil, action: nil)
    private let copyButton = NSButton(title: "Copy Notes", target: nil, action: nil)
    let dismissButton = NSButton(title: "Dismiss", target: nil, action: nil)

    private(set) var renderedTitles: [String] = []
    private(set) var renderedDetails: [String] = []
    var headlineSubtitle: String { subtitleLabel.stringValue }
    var isWindowVisible: Bool { window?.isVisible ?? false }

    init(store: MigrationNotesStore, onOpenLog: (() -> Void)? = nil, onDismiss: (() -> Void)? = nil) {
        self.store = store
        self.onOpenLog = onOpenLog
        self.onDismiss = onDismiss
        let window = WizardWindowFactory.makeWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 500))
        window.title = MigrationNotesPresentation.windowTitle
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
        window.delegate = self
        buildUI(in: window)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(bundle: MigrationNotesBundle, activate: Bool = true) {
        self.bundle = bundle
        render(bundle)
        if activate { NSApp.activate(ignoringOtherApps: true) }
        window?.center()
        window?.makeKeyAndOrderFront(nil)
    }

    @objc func dismissNotes() {
        store.markDismissed()
        fireOnDismissOnce()
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        store.markDismissed()
        fireOnDismissOnce()
    }

    private func fireOnDismissOnce() {
        guard let callback = onDismiss else { return }
        onDismiss = nil
        callback()
    }

    @objc private func copyNotesTapped() {
        guard let bundle else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(MigrationNotesPresentation.formattedText(for: bundle), forType: .string)
    }

    @objc private func openLogTapped() {
        onOpenLog?()
    }

    private func render(_ bundle: MigrationNotesBundle) {
        subtitleLabel.stringValue = MigrationNotesPresentation.headerSubtitle(for: bundle)
        for view in cardsStack.arrangedSubviews {
            cardsStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        renderedTitles = []
        renderedDetails = []
        for note in bundle.notes {
            cardsStack.addArrangedSubview(makeCard(for: note))
            renderedTitles.append(note.title)
            renderedDetails.append(note.detail)
        }
    }

    private func makeCard(for note: MigrationNote) -> NSView {
        let iconName = note.severity == .warning ? "exclamationmark.triangle.fill" : "info.circle.fill"
        let iconColor: NSColor = note.severity == .warning ? .systemOrange : .systemBlue
        let icon = NSImageView()
        let cfg = NSImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        icon.image = NSImage(systemSymbolName: iconName, accessibilityDescription: note.severity.rawValue)?
            .withSymbolConfiguration(cfg)
        icon.contentTintColor = iconColor
        icon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 20),
            icon.heightAnchor.constraint(equalToConstant: 20),
        ])

        let heading = NSTextField(wrappingLabelWithString: note.title)
        heading.font = .systemFont(ofSize: 13, weight: .semibold)
        heading.isSelectable = true
        heading.maximumNumberOfLines = 0

        let titleRow = NSStackView(views: [icon, heading])
        titleRow.orientation = .horizontal
        titleRow.alignment = .top
        titleRow.spacing = 8

        let body = NSTextField(wrappingLabelWithString: note.detail)
        body.font = .systemFont(ofSize: 12)
        body.textColor = .secondaryLabelColor
        body.isSelectable = true
        body.maximumNumberOfLines = 0

        let card = WizardCardStackView(views: [titleRow, body])
        card.orientation = .vertical
        card.alignment = .leading
        card.spacing = 8
        card.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        card.translatesAutoresizingMaskIntoConstraints = false
        card.widthAnchor.constraint(equalToConstant: 544).isActive = true
        return card
    }

    private func buildUI(in window: NSWindow) {
        guard let content = window.contentView else { return }

        titleLabel.font = .systemFont(ofSize: 20, weight: .semibold)
        titleLabel.maximumNumberOfLines = 0
        subtitleLabel.font = .systemFont(ofSize: 13)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.maximumNumberOfLines = 0

        let header = NSStackView(views: [titleLabel, subtitleLabel])
        header.orientation = .vertical
        header.alignment = .leading
        header.spacing = 6

        cardsStack.orientation = .vertical
        cardsStack.alignment = .leading
        cardsStack.spacing = 10
        cardsStack.translatesAutoresizingMaskIntoConstraints = false

        let docView = FlippedContainerView()
        docView.translatesAutoresizingMaskIntoConstraints = false
        docView.addSubview(cardsStack)
        NSLayoutConstraint.activate([
            cardsStack.topAnchor.constraint(equalTo: docView.topAnchor),
            cardsStack.leadingAnchor.constraint(equalTo: docView.leadingAnchor),
            cardsStack.trailingAnchor.constraint(equalTo: docView.trailingAnchor),
            cardsStack.bottomAnchor.constraint(equalTo: docView.bottomAnchor),
        ])

        scrollView.documentView = docView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            docView.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
            scrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: 260),
        ])

        openLogButton.target = self
        openLogButton.action = #selector(openLogTapped)
        openLogButton.isHidden = onOpenLog == nil

        copyButton.target = self
        copyButton.action = #selector(copyNotesTapped)

        dismissButton.target = self
        dismissButton.action = #selector(dismissNotes)
        dismissButton.keyEquivalent = "\r"

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let footer = NSStackView(views: [openLogButton, copyButton, spacer, dismissButton])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 10

        let root = NSStackView(views: [header, scrollView, footer])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 14
        root.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(root)

        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: content.topAnchor, constant: 24),
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 28),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -28),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -22),
            scrollView.widthAnchor.constraint(equalTo: root.widthAnchor),
            footer.widthAnchor.constraint(equalTo: root.widthAnchor),
        ])
    }
}

private final class FlippedContainerView: NSView {
    override var isFlipped: Bool { true }
}
