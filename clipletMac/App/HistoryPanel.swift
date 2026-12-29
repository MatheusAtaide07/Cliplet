import AppKit
import Carbon.HIToolbox
import ClipletKit
import ClipletUI
import SwiftUI

/// What the panel is showing. A new one each time it opens.
@MainActor
@Observable
final class PanelState {
    /// Off while it is below the edge of the screen.
    var isShown = false
    var isSearching = false
    /// The board being made or changed, in place of the entries.
    var editing: BoardDraft?
    /// The entry shown in full, in place of the others.
    var showing: EntrySummary?
}

/// The paperclip in the menu bar, and the panel that it and ⇧⌘V bring up from the bottom of the
/// screen. Picking an entry copies it and closes the panel. The app you were in stays in front,
/// ready to paste into.
@MainActor
final class HistoryPanel: NSObject, NSWindowDelegate {
    private let model: HistoryModel
    private let capture: ClipboardCapture
    private let openSettings: (SettingsTab) -> Void
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private var hotKey: HotKey?
    private var window: NSPanel?
    private var state = PanelState()
    private var outsideClicks: Any?
    private var closedAt = Date.distantPast

    init(model: HistoryModel, capture: ClipboardCapture, openSettings: @escaping (SettingsTab) -> Void) {
        self.model = model
        self.capture = capture
        self.openSettings = openSettings
        super.init()
        item.button?.target = self
        item.button?.action = #selector(clicked)
        item.button?.sendAction(on: [.leftMouseDown, .rightMouseDown])
        capture.onPause = { [weak self] in self?.updateIcon() }
        updateIcon()
        hotKey = HotKey(keyCode: kVK_ANSI_V, modifiers: cmdKey | shiftKey) { [weak self] in self?.toggle() }
    }

    private func updateIcon() {
        let label = capture.isPaused ? "Cliplet, paused" : "Cliplet"
        item.button?.image = NSImage(systemSymbolName: "paperclip", accessibilityDescription: label)
        item.button?.appearsDisabled = capture.isPaused
        item.button?.toolTip = label
    }

    // MARK: - The paperclip

    @objc private func clicked() {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseDown || event?.modifierFlags.contains(.control) == true {
            close()
            showMenu()
        } else if window != nil || Date().timeIntervalSince(closedAt) > 0.2 {
            // Otherwise this click just closed it, by being outside, and must not open it again.
            toggle()
        }
    }

    private func showMenu() {
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
            let entry = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
            entry.target = self
            return entry
        }
        let open = add("Open Cliplet", #selector(toggle), key: hotKey?.isOn == true ? "v" : "")
        open.keyEquivalentModifierMask = [.command, .shift]
        add("Pause Capturing", #selector(togglePause)).state = capture.isPaused ? .on : .off
        menu.addItem(.separator())
        _ = add("Settings…", #selector(showSettings))
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Cliplet", action: #selector(NSApplication.terminate), keyEquivalent: "")
        // Only for this click: with a menu set, the left button would open it too.
        item.menu = menu
        item.button?.performClick(nil)
        item.menu = nil
    }

    @objc private func togglePause() { capture.isPaused.toggle() }
    @objc private func showSettings() { openSettings(.general) }

    // MARK: - The panel

    @objc func toggle() {
        if window == nil { open() } else { close() }
    }

    func open() {
        guard window == nil, let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? .main
        else { return }
        model.reload()
        let state = PanelState()
        self.state = state
        // As wide as the screen and taller than what shows, which slides in it. Clicks go through
        // where it is empty.
        let area = screen.frame
        let panel = KeyPanel(contentRect: CGRect(x: area.minX, y: area.minY, width: area.width, height: HistoryView.windowHeight),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.level = .popUpMenu // over the Dock
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.animationBehavior = .none
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.title = "Cliplet"
        panel.delegate = self
        panel.onEscape = { [weak self] in self?.escape() }
        panel.scrollsSideways = { state.showing == nil }
        let host = NSHostingView(rootView: HistoryView(
            model: model, capture: capture, state: state,
            pick: { [weak self] entries in self?.model.copy(entries) { self?.close() } },
            openSettings: { [weak self] tab in self?.close(); self?.openSettings(tab) }))
        host.sizingOptions = []
        panel.contentView = host
        window = panel
        panel.makeKeyAndOrderFront(nil)
        item.button?.highlight(true)
        DispatchQueue.main.async { state.isShown = true } // once it is drawn below the edge
        outsideClicks = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.closeUnlessAsking() }
        }
    }

    func close() {
        guard let panel = window else { return }
        window = nil
        closedAt = Date()
        model.stopSelecting()
        if let outsideClicks { NSEvent.removeMonitor(outsideClicks) }
        outsideClicks = nil
        panel.delegate = nil
        item.button?.highlight(false)
        state.isShown = false
        DispatchQueue.main.asyncAfter(deadline: .now() + HistoryView.closingTime) { [self] in
            panel.close()
            // It opens with everything the next time, unless it is already open again.
            if window == nil, model.filters.isActive {
                model.filters = Filters()
                model.reload()
            }
        }
    }

    /// One step back: out of the board editor, out of the entry shown in full, out of the search,
    /// out of selecting, and then out of the panel.
    private func escape() {
        if state.editing != nil {
            state.editing = nil
        } else if state.showing != nil {
            state.showing = nil
        } else if state.isSearching {
            state.isSearching = false
        } else if model.selection != nil {
            model.stopSelecting()
        } else {
            close()
        }
    }

    /// Its own questions ("Delete this entry?") take the focus too.
    private func closeUnlessAsking() {
        if window?.attachedSheet == nil { close() }
    }

    func windowDidResignKey(_ notification: Notification) {
        DispatchQueue.main.async { [self] in
            if window?.isKeyWindow == false { closeUnlessAsking() }
        }
    }
}

/// Takes clicks and keys without bringing Cliplet to the front.
private final class KeyPanel: NSPanel {
    var onEscape: () -> Void = {}
    var scrollsSideways: () -> Bool = { true }
    override var canBecomeKey: Bool { true }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .keyDown where event.keyCode == kVK_Escape && !isComposing:
            onEscape()
        case .scrollWheel where scrollsSideways():
            super.sendEvent(sideways(event))
        default:
            super.sendEvent(event)
        }
    }

    /// Esc first belongs to an input method in the middle of a word.
    private var isComposing: Bool { (firstResponder as? NSTextView)?.hasMarkedText() == true }

    /// The entries only scroll sideways, and a mouse wheel only turns up and down.
    private func sideways(_ event: NSEvent) -> NSEvent {
        guard !event.hasPreciseScrollingDeltas, event.scrollingDeltaX == 0, let copy = event.cgEvent?.copy() else { return event }
        for (from, to) in [(CGEventField.scrollWheelEventDeltaAxis1, CGEventField.scrollWheelEventDeltaAxis2),
                           (.scrollWheelEventPointDeltaAxis1, .scrollWheelEventPointDeltaAxis2),
                           (.scrollWheelEventFixedPtDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis2)] {
            let delta = copy.getIntegerValueField(from)
            copy.setIntegerValueField(from, value: 0)
            copy.setIntegerValueField(to, value: delta)
        }
        return NSEvent(cgEvent: copy) ?? event
    }
}
