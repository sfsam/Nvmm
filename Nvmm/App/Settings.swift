//
//  Nvmm
//  Settings.swift
//
//  The user defaults the app reads, and the window that edits them.
//
//  Settings normally take effect as they are changed. Text thickness waits for
//  a short pause in slider movement so dragging does not repeatedly rebuild the
//  app-wide glyph cache. A setting consulted at the moment it matters is simply
//  read then; window state is reapplied by `WindowController.observeSettings`.
//

import Cocoa
import Sparkle

/// The app's user defaults.
enum Settings {
    nonisolated enum AppearanceMode: Int, CaseIterable {
        case system
        case light
        case dark
        case neovimBackground
    }

    /// Whether a document opens as a buffer in the current tabpage rather
    /// than in a new tabpage. Applies to Finder and drag-and-drop opens, the
    /// Open panel, files given to the `nvmm` command, and New Tab, which it
    /// renames New Buffer.
    static let openFilesInBuffersKey = "NVOpenFilesInBuffersInsteadOfTabs"

    /// Whether closing the last window quits the app.
    static let terminateAfterLastWindowKey = "NVShouldTerminateAfterLastWindowClosed"

    /// Whether the title bar is transparent, so the editor's background color
    /// runs behind it.
    static let titlebarAppearsTransparentKey = "NVTitlebarAppearsTransparent"

    /// How editor windows choose their AppKit appearance.
    static let appearanceModeKey = "NVAppearanceMode"

    /// Whether the window represents its current local file in the title bar.
    /// Has no settings-window checkbox; it is on unless the key is set by hand.
    static let documentProxyIconKey = "NVEnableDocumentProxyIcon"

    /// Whether the window shows a vertical scrollbar down its trailing edge.
    static let verticalScrollbarKey = "NVEnableVerticalScrollbar"

    /// Whether the window shows a progress bar for Neovim's running tasks. On
    /// unless the user turns it off.
    static let progressBarKey = "NVEnableProgressBar"

    /// Whether the mouse cursor reflects what it is over — an I-beam over text,
    /// a resize cursor over a separator. Has no settings-window checkbox; it is
    /// on unless the key is set by hand.
    static let contextSensitiveCursorKey = "NVEnableContextSensitiveMouseCursor"

    /// Whether Powerline separators use cell-aligned native geometry. Has no
    /// settings-window checkbox; it is on unless the key is set by hand.
    static let nativePowerlineSymbolsKey = "NVEnableNativePowerlineSymbols"

    /// Which Option keys send `<M-…>` to Neovim instead of typing the
    /// keyboard layout's characters.
    static let optionAsMetaKey = "NVOptionAsMeta"

    /// Zero disables the cursor trail; larger values select longer trails.
    static let cursorTrailStrengthKey = "NVCursorTrailStrength"

    /// Zero disables thickening; positive values are CoreText strengths.
    static let fontThicknessKey = "NVFontThickness"

    /// Whether runs of ASCII punctuation are shaped together so the font's
    /// programming ligatures form. Off unless the user turns it on.
    static let ligaturesKey = "NVEnableLigatures"

    /// Whether new windows run the Neovim at `customNeovimPathKey` instead of
    /// the bundled copy. Off unless the user turns it on.
    static let useCustomNeovimKey = "NVUseCustomNeovim"

    /// The absolute path of the Neovim executable to run when
    /// `useCustomNeovimKey` is on, stored exactly as entered.
    static let customNeovimPathKey = "NVCustomNeovimPath"

    /// Whether Neovim's colors are taken as Display P3 rather than sRGB, which
    /// makes them more saturated on a wide-gamut display. Has no
    /// settings-window checkbox and is read once, so a change takes effect at
    /// the next launch.
    static let useP3ColorSpaceKey = "NVUseP3ColorSpace"

    nonisolated static let cursorTrailStrengthMinimum = 0
    nonisolated static let cursorTrailDurations: [TimeInterval] =
        [0.08, 0.125, 0.2]
    nonisolated static let cursorTrailStrengthMaximum =
        cursorTrailDurations.count
    nonisolated static let fontThicknessMinimum = 0
    nonisolated static let fontThicknessMaximum = 255
    nonisolated static let fontThicknessValues = [0, 50, 150, 250]

    static var openFilesInBuffers: Bool {
        UserDefaults.standard.bool(forKey: openFilesInBuffersKey)
    }

    static var terminateAfterLastWindow: Bool {
        UserDefaults.standard.bool(forKey: terminateAfterLastWindowKey)
    }

    static var titlebarAppearsTransparent: Bool {
        UserDefaults.standard.bool(forKey: titlebarAppearsTransparentKey)
    }

    static var appearanceMode: AppearanceMode {
        AppearanceMode(rawValue:
            UserDefaults.standard.integer(forKey: appearanceModeKey)) ?? .system
    }

    static var documentProxyIcon: Bool {
        UserDefaults.standard.bool(forKey: documentProxyIconKey)
    }

    static var verticalScrollbar: Bool {
        UserDefaults.standard.bool(forKey: verticalScrollbarKey)
    }

    static var progressBar: Bool {
        UserDefaults.standard.bool(forKey: progressBarKey)
    }

    static var contextSensitiveCursor: Bool {
        UserDefaults.standard.bool(forKey: contextSensitiveCursorKey)
    }

    static var nativePowerlineSymbols: Bool {
        UserDefaults.standard.bool(forKey: nativePowerlineSymbolsKey)
    }

    static var optionAsMeta: OptionAsMeta {
        OptionAsMeta(rawValue:
            UserDefaults.standard.integer(forKey: optionAsMetaKey)) ?? .off
    }

    static var cursorTrailStrength: Int {
        min(max(UserDefaults.standard.integer(forKey: cursorTrailStrengthKey),
                cursorTrailStrengthMinimum), cursorTrailStrengthMaximum)
    }

    /// How long a cursor trail lasts, or nil when trails are off.
    static var cursorTrailDuration: TimeInterval? {
        let strength = cursorTrailStrength
        return strength > 0 ? cursorTrailDurations[strength - 1] : nil
    }

    static var fontThickness: Int {
        min(max(UserDefaults.standard.integer(forKey: fontThicknessKey),
                fontThicknessMinimum), fontThicknessMaximum)
    }

    static var ligatures: Bool {
        UserDefaults.standard.bool(forKey: ligaturesKey)
    }

    static var useCustomNeovim: Bool {
        UserDefaults.standard.bool(forKey: useCustomNeovimKey)
    }

    static var customNeovimPath: String {
        UserDefaults.standard.string(forKey: customNeovimPathKey) ?? ""
    }

    static let useP3ColorSpace =
        UserDefaults.standard.bool(forKey: useP3ColorSpaceKey)

    /// The slider detent nearest to an existing thickness default.
    nonisolated static func fontThicknessLevel(for value: Int) -> Int {
        let value = min(max(value, fontThicknessMinimum),
                        fontThicknessMaximum)
        var nearest = 0
        var distance = Int.max
        for (index, candidate) in fontThicknessValues.enumerated() {
            let next = abs(candidate - value)
            if next <= distance {
                nearest = index
                distance = next
            }
        }
        return nearest
    }

    /// The canonical thickness for a slider detent.
    nonisolated static func fontThicknessValue(for level: Int) -> Int {
        let index = min(max(level, 0), fontThicknessValues.count - 1)
        return fontThicknessValues[index]
    }

    /// Registers settings whose resting value is not supplied by the relevant
    /// typed `UserDefaults` accessor.
    static func registerDefaults() {
        UserDefaults.standard.register(defaults: [
            appearanceModeKey: AppearanceMode.system.rawValue,
            contextSensitiveCursorKey: true,
            documentProxyIconKey: true,
            nativePowerlineSymbolsKey: true,
            progressBarKey: true,
            fontThicknessKey: 50,
        ])
    }
}

/// The settings window: immediate bindings plus debounced font rasterization.
///
/// Ordinary controls write their defaults continuously. Text thickness waits
/// briefly after slider movement because changing it invalidates a GPU cache.
final class SettingsWindowController: NSWindowController {
    private static let fontThicknessDebounce = Duration.milliseconds(500)

    private var fontThicknessSlider: NSSlider!
    private var appearancePopup: NSPopUpButton!
    private var optionAsMetaPopup: NSPopUpButton!
    private var neovimPopup: NSPopUpButton!
    private var appliedFontThicknessLevel = 0
    private var pendingFontThicknessTask: Task<Void, Never>?

    convenience init(updater: SPUUpdater) {
        let neovimLabel = NSTextField(labelWithString:
            String(localized: "Neovim"))
        let behaviorLabel = NSTextField(labelWithString:
            String(localized: "Behavior"))
        let appearanceLabel = NSTextField(labelWithString:
            String(localized: "Appearance"))
        let windowLabel = NSTextField(labelWithString:
            String(localized: "Window"))
        let textLabel = NSTextField(labelWithString:
            String(localized: "Text"))
        let thicknessLabel = NSTextField(labelWithString:
            String(localized: "Text thickness"))
        let cursorTrailLabel = NSTextField(labelWithString:
            String(localized: "Cursor trail"))
        let optionAsMetaLabel = NSTextField(labelWithString:
            String(localized: "Option as Meta"))

        let buffers = Self.checkbox(
            String(localized: "Use buffers instead of tabs"),
            key: Settings.openFilesInBuffersKey)
        let buffersNote = Self.note(String(localized:
            "Files from File ▸ Open…, the Finder, the nvmm command, or an Option-drop open as buffers."))

        let terminate = Self.checkbox(
            String(localized: "Terminate after last window closed"),
            key: Settings.terminateAfterLastWindowKey)

        let optionAsMeta = NSPopUpButton(frame: .zero, pullsDown: false)
        optionAsMeta.addItems(withTitles: [
            String(localized: "Off"),
            String(localized: "Left Option key"),
            String(localized: "Right Option key"),
            String(localized: "Both Option keys"),
        ])
        for (setting, item) in zip(OptionAsMeta.allCases,
                                   optionAsMeta.itemArray) {
            item.tag = setting.rawValue
        }
        optionAsMeta.identifier = .init("optionAsMeta")
        let optionAsMetaNote = Self.note(String(localized:
            "Option with another key sends <M-…> instead of typing a special character."))

        // Bound to the updater rather than its default, so that turning
        // checks on also schedules the next one.
        let updates = NSButton(checkboxWithTitle: String(localized:
            "Automatically check for updates"),
            target: nil, action: nil)
        updates.bind(.value, to: updater,
                     withKeyPath: "automaticallyChecksForUpdates")

        let titlebar = Self.checkbox(
            String(localized: "Transparent title bar"),
            key: Settings.titlebarAppearsTransparentKey)

        let neovim = NSPopUpButton(frame: .zero, pullsDown: false)
        (neovim.cell as? NSPopUpButtonCell)?.lineBreakMode = .byTruncatingMiddle
        neovim.identifier = .init("neovim")
        let neovimNote = Self.note(String(localized: "Applies to new windows."))

        let appearance = NSPopUpButton(frame: .zero, pullsDown: false)
        appearance.addItems(withTitles: [
            String(localized: "System"),
            String(localized: "Light"),
            String(localized: "Dark"),
            String(localized: "Use Neovim ‘background’ option"),
        ])
        for (mode, item) in zip(Settings.AppearanceMode.allCases,
                                appearance.itemArray) {
            item.tag = mode.rawValue
        }
        appearance.identifier = .init("appearanceMode")

        let scrollbar = Self.checkbox(
            String(localized: "Vertical scrollbar"),
            key: Settings.verticalScrollbarKey)
        let scrollbarNote = Self.note(String(localized:
            "Scrolls by buffer lines, not visual lines."))

        let ligatures = Self.checkbox(
            String(localized: "Programming ligatures"),
            key: Settings.ligaturesKey)
        let ligaturesNote = Self.note(String(localized:
            "Requires a font with programming ligatures, such as Fira Code."))

        let thickness = NSSlider(value: 0, minValue: 0, maxValue: 3,
                                 target: nil, action: nil)
        thickness.numberOfTickMarks = 4
        thickness.allowsTickMarkValuesOnly = true
        thickness.tickMarkPosition = .below
        thickness.isContinuous = true
        thickness.identifier = .init("fontThickness")
        thickness.widthAnchor.constraint(equalToConstant: 180).isActive = true

        let cursorTrail = NSSlider(
            value: 0,
            minValue: Double(Settings.cursorTrailStrengthMinimum),
            maxValue: Double(Settings.cursorTrailStrengthMaximum),
            target: nil, action: nil)
        cursorTrail.numberOfTickMarks = Settings.cursorTrailStrengthMaximum
            - Settings.cursorTrailStrengthMinimum + 1
        cursorTrail.allowsTickMarkValuesOnly = true
        cursorTrail.tickMarkPosition = .below
        cursorTrail.isContinuous = true
        cursorTrail.identifier = .init("cursorTrailStrength")
        cursorTrail.widthAnchor.constraint(equalToConstant: 180).isActive = true
        cursorTrail.bind(
            .value, to: NSUserDefaultsController.shared,
            withKeyPath: "values.\(Settings.cursorTrailStrengthKey)",
            options: [.continuouslyUpdatesValue: true])

        let empty = NSGridCell.emptyContentView
        let grid = NSGridView(views: [[neovimLabel, neovim],
                                      [empty, neovimNote],
                                      [appearanceLabel, appearance],
                                      [behaviorLabel, updates],
                                      [empty, terminate],
                                      [empty, buffers],
                                      [empty, buffersNote],
                                      [windowLabel, titlebar],
                                      [empty, scrollbar],
                                      [empty, scrollbarNote],
                                      [optionAsMetaLabel, optionAsMeta],
                                      [empty, optionAsMetaNote],
                                      [textLabel, ligatures],
                                      [empty, ligaturesNote],
                                      [thicknessLabel, thickness],
                                      [cursorTrailLabel, cursorTrail]])
        grid.translatesAutoresizingMaskIntoConstraints = false
        grid.rowAlignment = .firstBaseline
        grid.column(at: 0).xPlacement = .trailing
        grid.columnSpacing += 6

        // Make Neovim and Option as Meta popups same width as Appearance popup.
        // Needs the popups in the grid, their common ancestor. The Neovim
        // popup yields so a long path is truncated instead of widening both.
        neovim.widthAnchor.constraint(equalTo: appearance.widthAnchor)
            .isActive = true
        neovim.setContentCompressionResistancePriority(
            NSLayoutConstraint.Priority(1), for: .horizontal)
        optionAsMeta.widthAnchor.constraint(equalTo: appearance.widthAnchor)
            .isActive = true

        // Space below the last control of each group of settings.
        for item in [neovimNote, buffersNote, appearance, scrollbarNote,
                     optionAsMetaNote, ligaturesNote, thickness] {
            grid.cell(for: item)?.row?.bottomPadding = 12
        }

        let contentView = NSView()
        contentView.addSubview(grid)
        contentView.addConstraints(NSLayoutConstraint.constraints(
            withVisualFormat: "H:|-[grid]-|", metrics: nil,
            views: ["grid": grid]))
        contentView.addConstraints(NSLayoutConstraint.constraints(
            withVisualFormat: "V:|-[grid]-|", metrics: nil,
            views: ["grid": grid]))

        let panel = NSPanel(contentRect: .zero,
                            styleMask: [.titled, .closable],
                            backing: .buffered,
                            defer: false)
        panel.title = String(localized: "Settings")
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.contentView = contentView
        self.init(window: panel)

        fontThicknessSlider = thickness
        appearancePopup = appearance
        neovimPopup = neovim
        neovim.target = self
        neovim.action = #selector(neovimChanged)
        loadNeovim()
        appearance.target = self
        appearance.action = #selector(appearanceChanged)
        loadAppearance()
        optionAsMetaPopup = optionAsMeta
        optionAsMeta.target = self
        optionAsMeta.action = #selector(optionAsMetaChanged)
        loadOptionAsMeta()
        thickness.target = self
        thickness.action = #selector(fontThicknessChanged)
        loadFontThickness()
    }

    override func showWindow(_ sender: Any?) {
        if pendingFontThicknessTask == nil { loadFontThickness() }
        loadAppearance()
        loadOptionAsMeta()
        loadNeovim()
        super.showWindow(sender)
        window?.center()
    }

    @objc private func fontThicknessChanged(_ sender: NSSlider) {
        pendingFontThicknessTask?.cancel()
        let level = sender.integerValue
        guard level != appliedFontThicknessLevel else {
            pendingFontThicknessTask = nil
            return
        }
        pendingFontThicknessTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: Self.fontThicknessDebounce)
            } catch {
                return
            }
            self?.applyFontThickness(level: level)
            self?.pendingFontThicknessTask = nil
        }
    }

    @objc private func appearanceChanged(_ sender: NSPopUpButton) {
        guard Settings.AppearanceMode(rawValue: sender.selectedTag()) != nil else {
            return
        }
        UserDefaults.standard.set(sender.selectedTag(),
                                  forKey: Settings.appearanceModeKey)
    }

    @objc private func optionAsMetaChanged(_ sender: NSPopUpButton) {
        guard OptionAsMeta(rawValue: sender.selectedTag()) != nil else {
            return
        }
        UserDefaults.standard.set(sender.selectedTag(),
                                  forKey: Settings.optionAsMetaKey)
    }

    /// Picks a custom Neovim executable and selects it.
    ///
    /// Aliases are not resolved, so a symlink such as a package manager's
    /// `bin/nvim` is kept as chosen and survives upgrades of its target.
    /// The Neovim popup's items, identified by tag.
    private enum NeovimItem: Int {
        case bundled, custom, other
    }

    /// Rebuilds the Neovim popup from the defaults: Bundled, then the chosen
    /// custom nvim if there is one, then Other…, with the current choice
    /// selected.
    private func loadNeovim() {
        neovimPopup.removeAllItems()
        let menu = neovimPopup.menu!
        func add(_ title: String, _ tag: NeovimItem) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.tag = tag.rawValue
            menu.addItem(item)
        }

        let version = Bundle.main.object(
            forInfoDictionaryKey: "NvimVersion") as? String ?? ""
        add(version.isEmpty
                ? String(localized: "Bundled")
                : String(localized: "Bundled: \(version)"),
            .bundled)
        let path = Settings.customNeovimPath
        if !path.isEmpty {
            menu.addItem(.separator())
            add((path as NSString).abbreviatingWithTildeInPath, .custom)
            menu.item(withTag: NeovimItem.custom.rawValue)?.toolTip = path
        }
        menu.addItem(.separator())
        add(String(localized: "Other…"), .other)

        let custom = Settings.useCustomNeovim && !path.isEmpty
        neovimPopup.selectItem(
            withTag: (custom ? NeovimItem.custom : .bundled).rawValue)
    }

    @objc private func neovimChanged(_ sender: NSPopUpButton) {
        switch NeovimItem(rawValue: sender.selectedTag()) {
        case .bundled:
            UserDefaults.standard.set(false,
                                      forKey: Settings.useCustomNeovimKey)
        case .custom:
            UserDefaults.standard.set(true,
                                      forKey: Settings.useCustomNeovimKey)
        case .other:
            // Show the current choice again while the panel is up, so a
            // cancel leaves nothing to undo.
            loadNeovim()
            chooseNeovim()
        case nil:
            break
        }
    }

    /// Picks a custom Neovim executable and selects it.
    ///
    /// Aliases are not resolved, so a symlink such as a package manager's
    /// `bin/nvim` is kept as chosen and survives upgrades of its target.
    private func chooseNeovim() {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panel.message = String(localized: "Choose a Neovim executable.")
        let current = Settings.customNeovimPath
        if current.hasPrefix("/") {
            panel.directoryURL = URL(fileURLWithPath: current)
                .deletingLastPathComponent()
        }
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            let defaults = UserDefaults.standard
            defaults.set(url.path, forKey: Settings.customNeovimPathKey)
            defaults.set(true, forKey: Settings.useCustomNeovimKey)
            self?.loadNeovim()
        }
    }

    private func loadAppearance() {
        appearancePopup.selectItem(withTag: Settings.appearanceMode.rawValue)
    }

    private func loadOptionAsMeta() {
        optionAsMetaPopup.selectItem(withTag: Settings.optionAsMeta.rawValue)
    }

    private func applyFontThickness(level: Int) {
        UserDefaults.standard.set(Settings.fontThicknessValue(for: level),
                                  forKey: Settings.fontThicknessKey)
        appliedFontThicknessLevel = level
    }

    private func loadFontThickness() {
        appliedFontThicknessLevel = Settings.fontThicknessLevel(
            for: Settings.fontThickness)
        fontThicknessSlider.integerValue = appliedFontThicknessLevel
    }

    /// A checkbox whose value is the named default, written as it is clicked.
    private static func checkbox(_ title: String, key: String) -> NSButton {
        let button = NSButton(checkboxWithTitle: title, target: nil, action: nil)
        button.bind(.value,
                    to: NSUserDefaultsController.shared,
                    withKeyPath: "values.\(key)",
                    options: [.continuouslyUpdatesValue: true])
        return button
    }

    /// Secondary text explaining the checkbox above it.
    private static func note(_ text: String) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.textColor = .secondaryLabelColor
        field.lineBreakMode = .byWordWrapping
        field.font = .systemFont(ofSize: 12)
        field.setContentCompressionResistancePriority(
            NSLayoutConstraint.Priority(1), for: .horizontal)
        return field
    }

}
