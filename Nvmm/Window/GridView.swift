//
//  Nvmm
//  GridView.swift
//
//  A Metal-backed view that renders a grid snapshot.
//
//  Each frame draws cell backgrounds, procedural cell graphics, glyphs, line
//  decorations, the cursor, and an optional cursor smear. Rendering is
//  output is independent of the view's size: too small crops it, while too
//  large pads it. A grid, a font, and a render context must all be set before
//  the first draw.
//
//  The view is also the `NSTextInputClient`. Keyboard events in a text-entry
//  mode are offered to Cocoa so dead keys, multi-scalar emoji, and IMEs work;
//  the marked-text state machine lives in `TextInputCoordinator`, and the
//  provisional preedit is drawn in-grid over the cursor's row. Preedit
//  placement uses the window's editable-text geometry, fetched
//  asynchronously from Neovim and cached, so the synchronous text-input queries
//  never block; a generation counter discards geometry a later resize or focus
//  change has invalidated.
//

import AppKit
import Carbon.HIToolbox
import CoreText
import Metal
import QuartzCore
import simd

/// Rounds `value` up to the nearest multiple of `multiple`.
private func roundUp(_ value: CGFloat, toMultipleOf multiple: Int) -> CGFloat {
    let mult = CGFloat(multiple)
    return (value / mult).rounded(.up) * mult
}

/// Suppresses passive mouse movement that does not change Neovim's input.
nonisolated struct MouseMoveTracker {
    private var lastLocation: GridPoint?
    private var lastModifiers = ""

    mutating func shouldSend(location: GridPoint?, modifiers: String,
                             enabled: Bool) -> Bool {
        guard enabled, let location else {
            reset()
            return false
        }
        guard location != lastLocation || modifiers != lastModifiers else {
            return false
        }
        lastLocation = location
        lastModifiers = modifiers
        return true
    }

    mutating func reset() {
        lastLocation = nil
        lastModifiers = ""
    }
}

/// Turns precise trackpad scrolling into whole-cell steps. Movement short of
/// a cell is kept for the next event and rounds toward zero, so both
/// directions need a full cell and a small jitter sends nothing. Turning
/// around drops what was kept, so the first step back also needs one cell.
nonisolated struct ScrollAccumulator {
    private var remainder = SIMD2<Double>(0, 0)

    mutating func reset() { remainder = SIMD2<Double>(0, 0) }

    /// Adds a delta and returns the whole cells to scroll on each axis.
    mutating func cells(adding delta: SIMD2<Double>,
                        cellSize: SIMD2<Double>) -> SIMD2<Double> {
        remainder.replace(with: 0, where: remainder * delta .< 0)
        remainder += delta
        let whole = (remainder / cellSize).rounded(.towardZero)
        remainder -= whole * cellSize
        return whole
    }
}

/// Breaks the display link's strong target ownership while preserving its
/// Objective-C selector callback.
@MainActor
private final class CursorTrailDisplayLinkTarget: NSObject {
    weak var view: GridView?

    init(view: GridView) {
        self.view = view
    }

    @objc func frame(_ link: CADisplayLink) {
        guard let view else {
            link.invalidate()
            return
        }
        view.cursorTrailFrame(link)
    }
}

final class GridView: NSView, CALayerDelegate, NSTextInputClient,
                      TextInputCoordinatorDelegate, NSUserInterfaceValidations {
    private var metalLayer: CAMetalLayer!
    private let visualBellLayer = CALayer()

    private var renderContext: RenderContext?
    private(set) var fontFamily: FontFamily?
    private var grid: Grid?

    /// The shape of a line decoration, independent of grid position. Host-only:
    /// `makeLine` copies these fields into the `line_data` a shader reads.
    private struct LineMetrics {
        /// The line's y position as an offset from the font baseline.
        var ytranslate: Int16 = 0
        /// The pattern period for patterned lines; 0 for solid lines.
        var period: UInt16 = 0
        /// The line's thickness in pixels.
        var thickness: UInt16 = 0
        /// 0 = solid, 1 = dashed, 2 = dotted.
        var style: UInt16 = 0
    }

    // Cell metrics, in backing pixels unless noted.
    private var backingCellSize = NSSize(width: 1, height: 1)
    private var cellSizePixels = SIMD2<Float>(1, 1)
    private var baselineTranslate = SIMD2<Float>(0, 0)
    private var cursorHeightPixels: UInt32 = 1
    private var cursorTopPixels: UInt32 = 0
    private var boxLineWidth: UInt32 = 1
    private var cursorLineThickness: UInt32 = 2

    // Line-decoration shapes derived from the font metrics.
    private var underline = LineMetrics()
    private var underdouble = LineMetrics()
    private var underdotted = LineMetrics()
    private var underdashed = LineMetrics()
    private var undercurl = LineMetrics()
    private var overline = LineMetrics()
    private var strikethrough = LineMetrics()
    private var compositionUnderline = LineMetrics()

    // A small ring of frame buffers keeps frames from stalling on the GPU.
    private let frameBuffers = [MetalFrameBuffer(), MetalFrameBuffer(),
                                MetalFrameBuffer()]
    private var frameIndex: UInt64 = 0
    /// True from a redraw for a glyph atlas overflow until a frame draws
    /// without one.
    private var redrewForOverflow = false

    // Cursor blink and activation state.
    private var cursorOpacity: Float = 1
    private var blinkTimer: Timer?
    private var cursorFade: CursorFade?
    private var cursorFadeTimer: Timer?
    private var inactive = false

    private enum BlinkPhase { case off, on }

    // Cursor movement leaves one short Metal smear between the previous and
    // current positions. Neovim's destination remains authoritative.
    private struct CursorTrailState {
        var previous: CGRect
        var current: CGRect
        var color: RGBColor
        var duration: TimeInterval
        var startTime: CFTimeInterval
        /// When the frame being drawn will be shown: the start until the
        /// display link supplies its target timestamps.
        var frameTime: CFTimeInterval

        var progress: Float {
            Float(min(max((frameTime - startTime) / duration, 0), 1))
        }
    }
    private var cursorTrail: CursorTrailState?
    private lazy var cursorTrailDisplayLinkTarget =
        CursorTrailDisplayLinkTarget(view: self)
    private var cursorTrailDisplayLink: CADisplayLink?

    // MARK: Input

    /// Sends a key-notation payload to Neovim (`nvim_input`).
    var sendInput: ((String) -> Void)?

    /// Reports that AppKit resolved a new appearance for this editor view.
    var effectiveAppearanceDidChange: (() -> Void)?

    /// Reports a new backing scale or color space, once the drawable matches
    /// the view's new backing size.
    var backingPropertiesDidChange: (() -> Void)?

    /// Sends a mouse event to Neovim (`nvim_input_mouse`).
    var sendMouse: ((_ button: String, _ action: String, _ modifiers: String,
                     _ row: Int, _ col: Int) -> Void)?

    /// Opens a link's URL, for a Command-click on its text.
    var openLink: ((String) -> Void)?

    /// Sends committed text too large or multiline for `nvim_input` as a paste.
    var sendPaste: ((String) -> Void)?

    /// Feeds a raw key sequence to Neovim (`nvim_feedkeys`) for mode-aware
    /// Edit menu actions.
    var sendFeedkeys: ((String) -> Void)?

    /// Runs Find Next (true) or Find Previous (false).
    var findNext: ((Bool) -> Void)?

    /// Makes the Visual or Select selection the search pattern.
    var useSelectionForFind: (() -> Void)?

    /// Runs a mode-aware Undo or Redo in the ordered command stream.
    var sendUndoRedo: ((
        UndoRedoAction,
        @escaping @MainActor @Sendable (UndoRedoOutcome) -> Void
    ) -> Void)?

    /// Fetches the current window's editable-text geometry for preedit layout.
    /// Async so it never blocks the main thread; the reply is generation-checked
    /// and cached (see `refreshCompositionGeometry`).
    var fetchCompositionGeometry: (() async -> CompositionGeometry?)?

    /// Fetches the current Visual-mode selection, for a Look Up gesture made
    /// inside one. Async, and its reply is checked against the token and grid
    /// tick that were current when the gesture happened.
    var fetchVisualSelection: (() async -> VisualSelection?)?

    /// Per-button drag state. A `nil` origin means the press began outside the
    /// grid, so its drag and release are ignored. `location` and `modifiers`
    /// hold the most recent drag so the drag timer can resend it.
    private struct MousePress {
        var origin: GridPoint?
        var isDragging = false
        var location = GridPoint(row: 0, column: 0)
        var modifiers = ""
    }
    private var mouseState = [MousePress](
        repeating: MousePress(), count: GridView.mouseButtonNames.count)
    private var mouseMoveTracker = MouseMoveTracker()

    /// Resends the active drags at a fixed rate. A drag held past the grid edge
    /// keeps scrolling Neovim even while the pointer is stationary, so the drag
    /// must be resent when no mouse-moved events are arriving. Runs only while
    /// at least one button is dragging.
    private var dragTimer: DispatchSourceTimer?
    private var draggingButtons = 0
    private static let dragResendHz = 120

    /// Fractional trackpad scroll, spent one whole cell at a time.
    private var scrollAccumulator = ScrollAccumulator()

    private var trackingArea: NSTrackingArea?

    // MARK: Composition

    /// The marked-text state machine. Created in `init`; `self` is its delegate.
    private var textInputCoordinator: TextInputCoordinator!

    /// One synthetic preedit cell: the cell to draw, its grid position, the UTF-16
    /// range of the source marked grapheme (for hit testing), and whether it is
    /// marked text (underlined) or a displaced buffer cell.
    private struct CompositionRenderCell {
        var cell: Cell
        var position: SIMD2<Int16>
        var utf16Range: NSRange
        var marked: Bool
    }

    /// Protects async geometry-request ordering: `generation` invalidates a reply
    /// whose request a later resize/focus change superseded.
    private struct CompositionRequestState {
        var pending = false
        var generation: UInt64 = 0
    }

    /// The client-side anchor for the active marked session and the commit bridge
    /// that carries a just-committed width across to the next preedit's anchor.
    private struct CompositionSessionState {
        var anchored = false
        var awaitingCommitRedraw = false
        var anchor = GridPoint(row: 0, column: 0)
        var pendingAnchorAdvance = 0
    }

    /// The cached synthetic cells for the current preedit, plus the row and the
    /// half-open clear range they occupy.
    private struct CompositionRenderState {
        var cells: [CompositionRenderCell] = []
        var clearStart = 0
        var clearEnd = 0
        var row = 0
        var valid = false
        var background = RGBColor()
    }

    private var compositionRequest = CompositionRequestState()
    private var compositionSession = CompositionSessionState()
    private var compositionRender = CompositionRenderState()
    private var compositionGeometry: CompositionGeometry?
    private var compositionWidthPolicy = CompositionWidthPolicy()

    /// Builds the text and anchor point for a Look Up gesture.
    private let lookupController = LookupController()

    /// Whether runs of ASCII punctuation are shaped so the font's programming
    /// ligatures form.
    private var ligaturesEnabled = Settings.ligatures

    /// Per-row scratch: where each column's ligature glyph sits, or a zero
    /// placement for a column that renders from its own grapheme.
    private var ligatureRuns: [LigaturePlacement] = []

    // MARK: - Setup

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
        layerContentsPlacement = .topLeft
        // Force the backing layer so metalLayer is ready before any geometry or
        // configuration call touches it.
        _ = layer
        visualBellLayer.frame = metalLayer.bounds
        visualBellLayer.autoresizingMask = [
            .layerWidthSizable, .layerHeightSizable,
        ]
        visualBellLayer.opacity = 0
        visualBellLayer.backgroundColor = NSColor(
            red: 0.8, green: 0, blue: 0, alpha: 1).cgColor
        metalLayer.addSublayer(visualBellLayer)
        textInputCoordinator = TextInputCoordinator(delegate: self)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func makeBackingLayer() -> CALayer {
        let layer = CAMetalLayer()
        layer.delegate = self
        layer.pixelFormat = RenderContext.outputPixelFormat
        layer.colorspace = RenderContext.outputColorSpace
        layer.allowsNextDrawableTimeout = false
        layer.autoresizingMask = [.layerHeightSizable, .layerWidthSizable]
        layer.needsDisplayOnBoundsChange = true
        layer.presentsWithTransaction = true
        metalLayer = layer
        return layer
    }

    override var isFlipped: Bool { true }

    // MARK: - Configuration

    /// Sets the render context and binds the Metal layer to its device.
    func setRenderContext(_ context: RenderContext) {
        renderContext = context
        metalLayer.device = context.device
        needsDisplay = true
    }

    /// Briefly flashes the grid in response to Neovim's visual bell.
    func showVisualBell() {
        visualBellLayer.removeAnimation(forKey: "visualBell")
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = 1
        animation.toValue = 0
        animation.duration = 0.3
        visualBellLayer.add(animation, forKey: "visualBell")
    }

    /// Sets the font and recomputes cell and line-decoration metrics.
    func setFont(_ font: FontFamily, lineSpace: Int = 0) {
        clearCursorTrail()
        fontFamily = font
        // Shaped runs are keyed by face, so drop the ones this font retires.
        renderContext?.ligatureShaper.reset()

        let leading = font.leading.rounded(.down)
        let descent = font.descent.rounded(.down)
        let ascent = font.ascent.rounded(.down)
        let width = font.width.rounded(.down)

        // Cell metrics are in backing pixels. Quantize the cell to a whole
        // number of points so its point size is not fractional: otherwise a
        // grid with an odd cell count needs a fractional-point window size,
        // which AppKit rounds to a whole point, leaving the drawable a pixel
        // larger than the grid it holds — a thin strip of the clear color along
        // an edge. Rounding the cell up to a whole point keeps every window
        // size integral and the drawable exactly grid-sized. Vertical padding
        // is split around the font below.
        let scale = max(1, Int(font.scaleFactor.rounded()))
        let naturalHeight = leading + descent + ascent
        let naturalCellHeight = roundUp(max(CGFloat(scale), naturalHeight),
                                        toMultipleOf: scale)
        let spacedHeight = max(CGFloat(scale),
                               naturalHeight + CGFloat(lineSpace))
        let cellHeight = roundUp(spacedHeight, toMultipleOf: scale)
        let cellWidth = roundUp(width, toMultipleOf: scale)

        cellSizePixels = SIMD2<Float>(Float(cellWidth), Float(cellHeight))
        backingCellSize = convertSize(from: NSSize(width: cellWidth,
                                                   height: cellHeight))
        let textPadding = max(0, cellHeight - ascent - descent)
        let topPadding = (textPadding / 2).rounded(.down)
        baselineTranslate = SIMD2<Float>(0, Float(ascent + topPadding))
        let cursorHeight = min(naturalCellHeight, cellHeight)
        cursorHeightPixels = UInt32(cursorHeight)
        cursorTopPixels = UInt32((cellHeight - cursorHeight) / 2)

        let underlinePosition = font.underlinePosition
        let lineThickness = UInt16(floor(font.underlineThickness + 1.0))
        // The light box stroke, also used by outlined powerline symbols, is
        // the heavier of the underline and the font's own box line. Cap it
        // at a third of the cell so that heavy and double strokes still
        // leave a gap at their junctions.
        let fontBoxThickness = font.boxLineThickness.map {
            Int($0.rounded())
        } ?? 0
        let boxThickness = max(Int(lineThickness), fontBoxThickness)
        let boxLimit = max(1, Int(min(cellWidth, cellHeight)) / 3)
        boxLineWidth = UInt32(min(max(1, boxThickness), boxLimit))
        let scaleFactor = font.scaleFactor
        let underlineTranslate: Int16 = underlinePosition >= 0
            ? Int16(floor(underlinePosition + 0.5))
            : Int16(floor(underlinePosition - 0.5))

        strikethrough = LineMetrics(ytranslate: Int16(ascent / 3), period: 0,
                                     thickness: lineThickness, style: 0)

        underline = LineMetrics(ytranslate: underlineTranslate, period: 0,
                                 thickness: lineThickness, style: 0)

        // A preedit underline is heavier than a normal underline so the marked
        // text reads as provisional.
        compositionUnderline = underline
        compositionUnderline.thickness = max(underline.thickness * 2,
                                             UInt16((2 * scaleFactor).rounded(.up)))

        underdouble = underline
        underdouble.ytranslate -= Int16(lineThickness) * 2

        underdotted = underline
        underdotted.period = UInt16(max(4.0, floor(cellWidth / 3.0)))
        underdotted.thickness = max(lineThickness,
                                    UInt16((Double(underdotted.period) * 0.44).rounded(.up)))
        underdotted.style = 2

        underdashed = underline
        underdashed.period = UInt16(8 * scaleFactor)
        underdashed.style = 1

        let curl = Self.undercurlGeometry(
            underlineTranslate: underlineTranslate, cellWidth: cellWidth,
            scaleFactor: scaleFactor)
        undercurl = LineMetrics(ytranslate: curl.ytranslate, period: 0xFFFF,
                                 thickness: curl.thickness, style: 0)

        overline = LineMetrics(ytranslate: Int16(ascent), period: 0,
                                thickness: lineThickness, style: 0)

        cursorLineThickness = UInt32(2 * scaleFactor)
        metalLayer.contentsScale = scaleFactor
        lookupController.setFontFamily(font)
        updateCompositionLayout()
        needsDisplay = true
    }

    /// The undercurl quad's offset from the baseline and its height, in
    /// pixels. The wave (see line_fill) swings 0.08 cell widths to either
    /// side of the quad's center, plus a 2 px soft edge. At large sizes the
    /// quad grows to hold it, as much above as below, so the center stays.
    nonisolated static func undercurlGeometry(
        underlineTranslate: Int16, cellWidth: CGFloat, scaleFactor: CGFloat
    ) -> (ytranslate: Int16, thickness: UInt16) {
        let base = Int(4 * scaleFactor)
        let half = Int((0.08 * cellWidth + 2).rounded(.up))
        let thickness = max(base, 2 * half)
        return (underlineTranslate + Int16((thickness - base) / 2),
                UInt16(thickness))
    }

    /// The size of a single-width cell in the view's coordinate space.
    var cellSize: NSSize { backingCellSize }

    /// Font and cursor vertical metrics in backing pixels.
    var fontBaseline: CGFloat { CGFloat(baselineTranslate.y) }
    var cursorHeight: CGFloat { CGFloat(cursorHeightPixels) }

    /// The frame size needed to fit the current grid.
    var desiredFrameSize: NSSize {
        guard let grid else { return .zero }
        return NSSize(width: backingCellSize.width * CGFloat(grid.width),
                      height: backingCellSize.height * CGFloat(grid.height))
    }

    /// The largest grid that fits the current drawable size.
    var desiredGridSize: GridSize {
        let drawable = metalLayer.drawableSize
        return GridSize(width: Int(Float(drawable.width) / cellSizePixels.x),
                        height: Int(Float(drawable.height) / cellSizePixels.y))
    }

    // MARK: - Grid updates

    /// Publishes a new grid snapshot, redrawing and restarting the blink loop.
    func setGrid(_ newGrid: Grid) {
        let previousGrid = grid
        let previousSize = grid?.size
        grid = newGrid
        if !newGrid.mouseMoveEvent { mouseMoveTracker.reset() }
        // A new grid means any commit we were holding the final preedit frame
        // for has now landed.
        compositionSession.awaitingCommitRedraw = false

        let gridSizeChanged = previousSize != nil && previousSize != newGrid.size
        // A resize can reflow the buffer and move the cursor to a different
        // screen row while Cocoa keeps the same marked session alive. Across a
        // size change the newly published cursor is the authoritative location
        // of that insertion point.
        if gridSizeChanged, textInputCoordinator.isActive {
            let cursor = newGrid.cursor
            compositionSession.anchor = GridPoint(row: cursor.row,
                                                  column: cursor.column)
            compositionSession.pendingAnchorAdvance = 0
        }

        if textInputCoordinator.isActive, !newGrid.acceptsTextInput {
            textInputCoordinator.cancel(inputContext: inputContext)
            compositionStateDidChange()
        } else {
            if textInputCoordinator.isActive { compositionGeometry = nil }
            updateCompositionLayout()
            if textInputCoordinator.isActive { refreshCompositionGeometry() }
        }

        updateCursorTrail(from: previousGrid, to: newGrid,
                          sizeChanged: gridSizeChanged)
        restartBlink()
        needsDisplay = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        clearCursorTrail()
        super.setFrameSize(newSize)
        metalLayer.drawableSize = convertToBacking(newSize)
        textInputGeometryDidChange()
    }

    override func viewDidChangeBackingProperties() {
        clearCursorTrail()
        super.viewDidChangeBackingProperties()
        metalLayer.drawableSize = convertToBacking(bounds.size)
        backingPropertiesDidChange?()
        textInputGeometryDidChange()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearanceDidChange?()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { clearCursorTrail() }
        super.viewWillMove(toWindow: newWindow)
    }

    /// Disables blinking and forces a block-outline cursor, as inactive windows
    /// do in the system terminal.
    func setInactive() {
        guard !inactive else { return }
        inactive = true
        // Losing focus suspends an IME session but cancels a dead-key one.
        textInputCoordinator.suspendOrCancel(inputContext: inputContext)
        blinkTimer?.invalidate()
        blinkTimer = nil
        cancelCursorFade(opacity: 1)
        clearCursorTrail()
        needsDisplay = true
    }

    /// Restores the cursor style and blink loop from the current grid.
    func setActive() {
        guard inactive else { return }
        inactive = false
        textInputCoordinator.resume(inputContext: inputContext)
        restartBlink()
        needsDisplay = true
    }

    // MARK: - Cursor blink

    private func restartBlink() {
        blinkTimer?.invalidate()
        blinkTimer = nil
        cancelCursorFade(opacity: 1)

        guard !inactive, let grid, !grid.hideCursor,
              !shouldSuppressNvimCursorForComposition() else { return }
        let cursor = grid.cursor
        guard cursor.blinks, cursor.blinkon > 0, cursor.blinkoff > 0 else { return }
        scheduleBlink(afterMilliseconds: cursor.blinkwait, phase: .off)
    }

    private func scheduleBlink(afterMilliseconds ms: UInt16, phase: BlinkPhase) {
        blinkTimer = Timer.scheduledTimer(
            withTimeInterval: Double(ms) / 1000.0, repeats: false
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let grid = self.grid else { return }
                let cursor = grid.cursor
                switch phase {
                case .off:
                    self.beginCursorFade(
                        to: 0, phaseMilliseconds: cursor.blinkoff)
                    self.scheduleBlink(afterMilliseconds: cursor.blinkoff, phase: .on)
                case .on:
                    if !grid.hideCursor {
                        self.beginCursorFade(
                            to: 1, phaseMilliseconds: cursor.blinkon)
                    }
                    self.scheduleBlink(afterMilliseconds: cursor.blinkon, phase: .off)
                }
            }
        }
    }

    private func beginCursorFade(to opacity: Float,
                                 phaseMilliseconds: UInt16) {
        let now = CACurrentMediaTime()
        updateCursorFade(at: now)
        cursorFadeTimer?.invalidate()
        cursorFadeTimer = nil
        cursorFade = nil

        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            cursorOpacity = opacity
            needsDisplay = true
            return
        }

        let fade = CursorFade(from: cursorOpacity, to: opacity, start: now,
                              phaseMilliseconds: phaseMilliseconds)
        guard fade.duration > 0, fade.from != fade.to else {
            cursorOpacity = opacity
            needsDisplay = true
            return
        }

        cursorFade = fade
        scheduleCursorFadeStep(after: fade.timerInterval)
    }

    private func scheduleCursorFadeStep(after interval: TimeInterval) {
        let timer = Timer(timeInterval: interval, repeats: false) {
            [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = CACurrentMediaTime()
                // Absolute-time sampling skips stale steps after a delayed
                // callback. Shorten the last timer so the endpoint stays fixed.
                self.updateCursorFade(at: now)
                if let fade = self.cursorFade {
                    let remaining = fade.start + fade.duration - now
                    self.scheduleCursorFadeStep(
                        after: min(fade.timerInterval, remaining))
                }
            }
        }
        cursorFadeTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func updateCursorFade(at time: TimeInterval) {
        guard let cursorFade else { return }
        cursorOpacity = cursorFade.opacity(at: time)
        needsDisplay = true
        if cursorFade.isComplete(at: time) {
            cursorFadeTimer?.invalidate()
            cursorFadeTimer = nil
            self.cursorFade = nil
        }
    }

    private func cancelCursorFade(opacity: Float) {
        cursorFadeTimer?.invalidate()
        cursorFadeTimer = nil
        cursorFade = nil
        cursorOpacity = opacity
    }

    // MARK: - Rendering

    func display(_ layer: CALayer) {
        guard let grid, let font = fontFamily, let context = renderContext,
              grid.width > 0, grid.height > 0 else {
            return
        }

        let index = Int(frameIndex % UInt64(frameBuffers.count))
        let frame = frameBuffers[index]

        // If the buffer is still on the GPU, drop this frame and try next loop.
        guard frame.tryLock() else {
            needsDisplay = true
            return
        }

        renderFrame(grid: grid, font: font, context: context, frame: frame)
        frameIndex += 1
    }

    private func renderFrame(grid: Grid, font: FontFamily,
                             context: RenderContext,
                             frame: MetalFrameBuffer) {
        let glyphManager = context.glyphManager
        let cursor = grid.cursor
        let drawnShape = renderedCursorShape(grid: grid, cursor: cursor)
        let blockCursorApplies = drawnShape == .block

        let gridSize = grid.cellCount
        let stride = MemoryLayout<glyph_data>.stride
        let lineStride = MemoryLayout<line_data>.stride
        let cellGraphicStride = MemoryLayout<cell_graphic_data>.stride

        // Preedit cells are drawn on top of the grid: their glyphs and underlines
        // extend the glyph and line buffers, and their backgrounds (plus the
        // cleared range behind them) are full-block cell graphics.
        let compositionCellCount = compositionRender.valid
            ? compositionRender.cells.count : 0
        let compositionClearCount = compositionRender.valid
            ? max(0, compositionRender.clearEnd - compositionRender.clearStart) : 0
        let compositionBackgroundCount = compositionClearCount + compositionCellCount
        let renderCellCapacity = gridSize + compositionCellCount

        let uniformSize = MemoryLayout<uniform_data>.stride
        let backgroundSize = gridSize * MemoryLayout<UInt32>.stride
        let glyphSize = renderCellCapacity * stride
        let cellGraphicSize = (gridSize + compositionBackgroundCount) * cellGraphicStride
        let lineSize = renderCellCapacity * lineStride * 4

        // Pad for per-region alignment overallocation.
        let total = (256 * 5) + uniformSize + backgroundSize + glyphSize
                    + cellGraphicSize + lineSize
        guard frame.create(device: context.device, size: total) else {
            frame.unlock()
            return
        }

        let uniformRegion = frame.allocate(uniformSize)
        let backgroundRegion = frame.allocate(backgroundSize)
        let glyphRegion = frame.allocate(glyphSize)
        let cellGraphicRegion = frame.allocate(cellGraphicSize)
        let lineRegion = frame.allocate(lineSize)

        let uniforms = uniformRegion.ptr.bindMemory(to: uniform_data.self,
                                                    capacity: 1)
        let backgrounds = backgroundRegion.ptr.bindMemory(to: UInt32.self,
                                                          capacity: gridSize)
        let glyphs = glyphRegion.ptr.bindMemory(to: glyph_data.self,
                                                capacity: renderCellCapacity)
        let cellGraphics = cellGraphicRegion.ptr.bindMemory(
            to: cell_graphic_data.self,
            capacity: gridSize + compositionBackgroundCount)
        let lines = lineRegion.ptr.bindMemory(to: line_data.self,
                                              capacity: renderCellCapacity * 4)

        let drawable = metalLayer.drawableSize
        let pixelSize = SIMD2<Float>(2, -2)
            / SIMD2<Float>(Float(drawable.width), Float(drawable.height))

        let cursorAlpha = UInt32(
            (min(max(cursorOpacity, 0), 1) * 255).rounded())
        uniforms.pointee = uniform_data(
            pixel_size: pixelSize,
            cell_pixel_size: cellSizePixels,
            box_line_width: boxLineWidth,
            baseline: baselineTranslate,
            cursor_position: SIMD2<Int16>(Int16(cursor.column), Int16(cursor.row)),
            cursor_color: cursor.background.rgb | (cursorAlpha << 24),
            cursor_line_width: cursorLineThickness,
            cursor_height: cursorHeightPixels,
            cursor_top: cursorTopPixels,
            cursor_cell_width: UInt32(cursor.width),
            grid_width: UInt32(grid.width))

        var glyphCount = 0
        var cellGraphicCount = 0
        var lineCount = 0

        var undercurlNext = SIMD2<Int16>(-1, -1)
        var undercurlPosition: UInt16 = 0
        var underdottedNext = SIMD2<Int16>(-1, -1)
        var underdottedPosition: UInt16 = 0
        var underdashedNext = SIMD2<Int16>(-1, -1)
        var underdashedPosition: UInt16 = 0

        var backgroundIndex = 0
        let cellWidth = Int(cellSizePixels.x)
        let nativePowerlineSymbols = Settings.nativePowerlineSymbols
        // Each face's ASCII glyphs, indexed by face and then by byte.
        let asciiGlyphs = FontAttributes.allCases.map {
            glyphManager.asciiGlyphs(for: font.font($0))
        }
        for row in 0..<grid.height {
            if ligaturesEnabled {
                // The cursor's cell is shaped alone, in every shape and blink
                // phase, so the character it sits on always shows.
                let start = row * grid.width
                let breaking = row == cursor.row && !grid.hideCursor
                    ? cursor.column : nil
                context.ligatureShaper.shape(
                    row: grid.cells[start..<(start + grid.width)],
                    family: font, breakingAt: breaking, into: &ligatureRuns)
            }
            for col in 0..<grid.width {
                let originalCell = grid.cell(row, col)
                var cell = originalCell
                let hasBlockCursor = blockCursorApplies && row == cursor.row &&
                    col >= cursor.column && col < cursor.column + cursor.width
                if hasBlockCursor {
                    // Block cursors invert the cell through the normal grid
                    // passes, so fade their replacement colors in place.
                    cell = cell.recolored(
                        foreground: blendCursorColor(
                            cell.foreground, cursor.foreground),
                        background: blendCursorColor(
                            cell.background, cursor.background),
                        special: blendCursorColor(cell.special, cursor.special))
                }

                let gridpos = SIMD2<Int16>(Int16(col), Int16(row))
                var originalForeground = originalCell.foreground
                if originalCell.isDim {
                    originalForeground = dimColor(originalForeground,
                                                  originalCell.background)
                }
                var foreground = cell.foreground
                let background = cell.background
                var lineColor = cell.special

                if cell.isDim {
                    foreground = dimColor(foreground, background)
                    if !cell.hasSpecialColor { lineColor = foreground }
                }

                backgrounds[backgroundIndex] = originalCell.background.rgb
                backgroundIndex += 1

                if cell.hasLineEmphasis {
                    // Underline variants are mutually exclusive; undercurls win
                    // because they usually mark errors users want to see.
                    if cell.hasUndercurl {
                        undercurlPosition = undercurlNext == gridpos
                            ? undercurlPosition + 1 : 0
                        undercurlNext = SIMD2<Int16>(Int16(col + 1), Int16(row))
                        lines[lineCount] = makeLine(gridpos, lineColor, undercurl,
                                                    count: undercurlPosition)
                        lineCount += 1
                    } else if cell.hasUnderdouble {
                        lines[lineCount] = makeLine(gridpos, lineColor, underline)
                        lineCount += 1
                        lines[lineCount] = makeLine(gridpos, lineColor, underdouble)
                        lineCount += 1
                    } else if cell.hasUnderdotted {
                        underdottedPosition = underdottedNext == gridpos
                            ? underdottedPosition + 1 : 0
                        underdottedNext = SIMD2<Int16>(Int16(col + 1), Int16(row))
                        lines[lineCount] = makeLine(gridpos, lineColor, underdotted,
                                                    count: underdottedPosition)
                        lineCount += 1
                    } else if cell.hasUnderdashed {
                        underdashedPosition = underdashedNext == gridpos
                            ? underdashedPosition + 1 : 0
                        underdashedNext = SIMD2<Int16>(Int16(col + 1), Int16(row))
                        lines[lineCount] = makeLine(gridpos, lineColor, underdashed,
                                                    count: underdashedPosition)
                        lineCount += 1
                    } else if cell.hasUnderline {
                        lines[lineCount] = makeLine(gridpos, lineColor, underline)
                        lineCount += 1
                    }

                    if cell.hasOverline {
                        lines[lineCount] = makeLine(gridpos, lineColor, overline)
                        lineCount += 1
                    }

                    if cell.hasStrikethrough {
                        lines[lineCount] = makeLine(gridpos, lineColor, strikethrough)
                        lineCount += 1
                    }
                }

                if !cell.isEmpty {
                    if let kind = CellGraphicKind(
                        grapheme: cell.text,
                        nativePowerlineSymbols: nativePowerlineSymbols
                    ) {
                        cellGraphics[cellGraphicCount] = cell_graphic_data(
                            grid_position: gridpos,
                            cell_width: UInt32(cell.width),
                            color: originalForeground.opaque,
                            background_color: originalCell.background.opaque,
                            cursor_color: foreground.opaque,
                            cursor_background_color: background.opaque,
                            kind: kind.rawValue,
                            flags: hasBlockCursor
                                ? CELL_GRAPHIC_FLAG_CURSOR : 0)
                        cellGraphicCount += 1
                        continue
                    }

                    // A substituted glyph is already shaped, so it is drawn
                    // by identifier. One glyph can carry a whole ligature and
                    // reach back across every cell of the run, so the run is
                    // anchored at its first cell and declared that many cells
                    // wide — the extent the glyph pass lets its ink cover.
                    let placement = ligaturesEnabled
                        ? ligatureRuns[col] : LigaturePlacement()
                    let ligated = placement.glyph != 0
                    let glyph: CachedGlyph
                    if ligated {
                        glyph = glyphManager.glyph(
                            font: font.font(cell.fontAttributes),
                            glyphID: placement.glyph)
                    } else if cell.width == 1, let byte = cell.text.asciiByte,
                              let cached = asciiGlyphs[
                                cell.fontAttributes.rawValue][Int(byte)] {
                        glyph = cached
                    } else {
                        glyph = glyphManager.glyph(family: font, cell: cell,
                                                   foreground: foreground)
                    }
                    var rect = glyph.rect
                    var anchorCell = gridpos
                    var cellSpan = cell.width
                    if ligated {
                        rect.position.x += Int16(
                            cellWidth * (col - Int(placement.start)))
                        anchorCell = SIMD2<Int16>(placement.start, Int16(row))
                        cellSpan = Int(placement.length)
                    }

                    // A ligature leaves all but one of its cells empty.
                    if rect.size.x > 0, rect.size.y > 0 {
                        glyphs[glyphCount] = glyph_data(
                            grid_position: anchorCell,
                            cell_width: UInt32(cellSpan),
                            foreground_color: foreground.opaque,
                            atlas: glyph.format.rawValue, rect: rect)
                        glyphCount += 1
                    }
                }
            }
        }

        let gridGlyphCount = glyphCount
        let gridCellGraphicCount = cellGraphicCount
        let gridLineCount = lineCount

        if compositionRender.valid {
            appendComposition(glyphs: glyphs, glyphCount: &glyphCount,
                              cellGraphics: cellGraphics,
                              cellGraphicCount: &cellGraphicCount,
                              lines: lines, lineCount: &lineCount,
                              glyphManager: glyphManager, font: font,
                              p3Colors: context.p3Colors)
        }

        guard let metalBuffer = frame.metalBuffer else {
            // Successful frame creation guarantees a buffer. Retrying this
            // invariant failure like a transient drawable loss would spin.
            frame.unlock()
            return
        }
        guard let metalDrawable = metalLayer.nextDrawable() else {
            retryFrame(frame)
            return
        }

        guard encode(
            context: context, drawable: metalDrawable, buffer: metalBuffer,
            frame: frame, gridSize: gridSize,
            uniformOffset: uniformRegion.offset,
            backgroundOffset: backgroundRegion.offset,
            glyphOffset: glyphRegion.offset,
            gridGlyphCount: gridGlyphCount,
            compositionGlyphCount: glyphCount - gridGlyphCount,
            cellGraphicOffset: cellGraphicRegion.offset,
            gridCellGraphicCount: gridCellGraphicCount,
            compositionCellGraphicCount: cellGraphicCount - gridCellGraphicCount,
            lineOffset: lineRegion.offset, gridLineCount: gridLineCount,
            compositionLineCount: lineCount - gridLineCount,
            cursorSmear: cursorSmearData(),
            cursorShape: drawnShape,
            clearColor: Self.clearColor(for: grid.defaultBackground,
                                        p3Colors: context.p3Colors)
        ) else {
            retryFrame(frame)
            return
        }
    }

    /// Appends the preedit's synthetic cells after the grid's: full-block cell
    /// graphics for the cleared range and each cell's background, a glyph per
    /// non-blank cell, and a heavier accent underline under each marked cell —
    /// dimmed outside the active clause. Drawn after the grid so they layer on
    /// top.
    private func appendComposition(glyphs: UnsafeMutablePointer<glyph_data>,
                                   glyphCount: inout Int,
                                   cellGraphics: UnsafeMutablePointer<cell_graphic_data>,
                                   cellGraphicCount: inout Int,
                                   lines: UnsafeMutablePointer<line_data>,
                                   lineCount: inout Int,
                                   glyphManager: GlyphManager, font: FontFamily,
                                   p3Colors: Bool) {
        let accent = compositionAccentColor(p3Colors: p3Colors)
        let activeClause = textInputCoordinator.selectedRange()
        let hasActiveClause = activeClause.location != NSNotFound &&
                              activeClause.length > 0
        let row = Int16(compositionRender.row)

        let clear = compositionRender.background.opaque
        for col in compositionRender.clearStart..<compositionRender.clearEnd {
            cellGraphics[cellGraphicCount] = cell_graphic_data(
                grid_position: SIMD2<Int16>(Int16(col), row), cell_width: 1,
                color: clear, background_color: clear,
                cursor_color: clear, cursor_background_color: clear,
                kind: CellGraphicKind.fullBlock.rawValue, flags: 0)
            cellGraphicCount += 1
        }

        for entry in compositionRender.cells {
            let cell = entry.cell
            let background = cell.background.opaque
            cellGraphics[cellGraphicCount] = cell_graphic_data(
                grid_position: entry.position, cell_width: UInt32(cell.width),
                color: background, background_color: background,
                cursor_color: background,
                cursor_background_color: background,
                kind: CellGraphicKind.fullBlock.rawValue, flags: 0)
            cellGraphicCount += 1

            if !cell.isEmpty {
                let glyph = glyphManager.glyph(family: font, cell: cell,
                                               foreground: cell.foreground)
                glyphs[glyphCount] = glyph_data(grid_position: entry.position,
                                                cell_width: UInt32(cell.width),
                                                foreground_color:
                                                    cell.foreground.opaque,
                                                atlas: glyph.format.rawValue,
                                                rect: glyph.rect)
                glyphCount += 1
            }

            if entry.marked {
                let active = !hasActiveClause ||
                    NSIntersectionRange(entry.utf16Range, activeClause).length > 0
                let opacity: UInt8 = active ? 255 : 102 // 40% for inactive clauses
                lines[lineCount] = makeLine(entry.position, accent,
                                            compositionUnderline, opacity: opacity)
                lineCount += 1
                if cell.width == 2 {
                    let second = SIMD2<Int16>(entry.position.x + 1, entry.position.y)
                    lines[lineCount] = makeLine(second, accent, compositionUnderline,
                                                count: 1, opacity: opacity)
                    lineCount += 1
                }
            }
        }
    }

    /// The control-accent color in the color space the shaders read Neovim's
    /// colors in, used for the preedit underline.
    private func compositionAccentColor(p3Colors: Bool) -> RGBColor {
        let space: NSColorSpace = p3Colors ? .displayP3 : .sRGB
        let color = NSColor.controlAccentColor.usingColorSpace(space)
            ?? NSColor(srgbRed: 0, green: 122 / 255, blue: 1, alpha: 1)
                .usingColorSpace(space)!
        return RGBColor(red: UInt8((color.redComponent * 255).rounded()),
                        green: UInt8((color.greenComponent * 255).rounded()),
                        blue: UInt8((color.blueComponent * 255).rounded()))
    }

    /// The render pass clear color for the default background.
    ///
    /// Any pixel the grid does not cover — the sub-cell strip a fractional cell
    /// size can leave along an edge — takes this color, so it matches the text
    /// area instead of standing out against it.
    ///
    /// The drawable stores gamma-encoded Display P3. Neovim's background is
    /// read as sRGB, or as Display P3 with `p3Colors`. Clear values bypass the
    /// shaders, so AppKit performs the same conversion here.
    static func clearColor(for background: RGBColor,
                           p3Colors: Bool) -> MTLClearColor {
        let color = background.nsColor(p3Colors: p3Colors)
            .usingColorSpace(.displayP3)!
        return MTLClearColor(red: Double(color.redComponent),
                             green: Double(color.greenComponent),
                             blue: Double(color.blueComponent), alpha: 1)
    }

    private func retryFrame(_ frame: MetalFrameBuffer) {
        frame.unlock()
        needsDisplay = true
    }

    private func encode(context: RenderContext, drawable: CAMetalDrawable,
                        buffer: MTLBuffer, frame: MetalFrameBuffer,
                        gridSize: Int, uniformOffset: Int, backgroundOffset: Int,
                        glyphOffset: Int, gridGlyphCount: Int,
                        compositionGlyphCount: Int,
                        cellGraphicOffset: Int, gridCellGraphicCount: Int,
                        compositionCellGraphicCount: Int,
                        lineOffset: Int, gridLineCount: Int,
                        compositionLineCount: Int,
                        cursorSmear: cursor_smear_data?,
                        cursorShape: CursorShape?,
                        clearColor: MTLClearColor) -> Bool {
        let glyphStride = MemoryLayout<glyph_data>.stride
        let lineStride = MemoryLayout<line_data>.stride
        let cellGraphicStride = MemoryLayout<cell_graphic_data>.stride

        let descriptor = MTLRenderPassDescriptor()
        descriptor.colorAttachments[0].texture = drawable.texture
        descriptor.colorAttachments[0].clearColor = clearColor
        descriptor.colorAttachments[0].loadAction = .clear
        descriptor.colorAttachments[0].storeAction = .store

        guard let commandBuffer = context.commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(
                descriptor: descriptor) else {
            return false
        }

        encoder.setRenderPipelineState(context.backgroundPipeline)
        encoder.setVertexBuffer(buffer, offset: uniformOffset, index: 0)
        // Fragment passes share the cursor geometry in this uniform buffer.
        encoder.setFragmentBuffer(buffer, offset: uniformOffset, index: 0)
        encoder.setVertexBuffer(buffer, offset: backgroundOffset, index: 1)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0,
                               vertexCount: 4, instanceCount: gridSize)

        if cursorShape == .block {
            encoder.setRenderPipelineState(context.cursorPipeline)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0,
                                   vertexCount: 4, instanceCount: 1,
                                   baseInstance: 4)
        }

        if gridCellGraphicCount > 0 {
            encoder.setRenderPipelineState(context.cellGraphicPipeline)
            encoder.setVertexBufferOffset(cellGraphicOffset, index: 1)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0,
                                   vertexCount: 4, instanceCount: gridCellGraphicCount)
        }

        if gridGlyphCount > 0 {
            encoder.setRenderPipelineState(context.glyphPipeline)
            encoder.setVertexBufferOffset(glyphOffset, index: 1)
            encoder.setFragmentTexture(context.glyphManager.maskTexture, index: 0)
            encoder.setFragmentTexture(context.glyphManager.colorTexture, index: 1)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0,
                                   vertexCount: 4, instanceCount: gridGlyphCount)
        }

        if gridLineCount > 0 {
            encoder.setRenderPipelineState(context.linePipeline)
            encoder.setVertexBufferOffset(lineOffset, index: 1)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0,
                                   vertexCount: 4, instanceCount: gridLineCount)
        }

        // Preedit passes reuse the same pipelines, drawn after the grid so the
        // marked text and its cleared background land on top.
        if compositionCellGraphicCount > 0 {
            encoder.setRenderPipelineState(context.cellGraphicPipeline)
            encoder.setVertexBufferOffset(
                cellGraphicOffset + gridCellGraphicCount * cellGraphicStride, index: 1)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0,
                                   vertexCount: 4,
                                   instanceCount: compositionCellGraphicCount)
        }

        if compositionGlyphCount > 0 {
            encoder.setRenderPipelineState(context.glyphPipeline)
            encoder.setVertexBufferOffset(
                glyphOffset + gridGlyphCount * glyphStride, index: 1)
            encoder.setFragmentTexture(context.glyphManager.maskTexture, index: 0)
            encoder.setFragmentTexture(context.glyphManager.colorTexture, index: 1)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0,
                                   vertexCount: 4, instanceCount: compositionGlyphCount)
        }

        if compositionLineCount > 0 {
            encoder.setRenderPipelineState(context.linePipeline)
            encoder.setVertexBufferOffset(
                lineOffset + gridLineCount * lineStride, index: 1)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0,
                                   vertexCount: 4, instanceCount: compositionLineCount)
        }

        switch cursorShape {
        case .vertical:
            encoder.setRenderPipelineState(context.cursorPipeline)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0,
                                   vertexCount: 4, instanceCount: 1, baseInstance: 0)
        case .horizontal:
            encoder.setRenderPipelineState(context.cursorPipeline)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0,
                                   vertexCount: 4, instanceCount: 1, baseInstance: 1)
        case .blockOutline:
            encoder.setRenderPipelineState(context.cursorPipeline)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0,
                                   vertexCount: 4, instanceCount: 4, baseInstance: 0)
        case .block, .none:
            break // Block cursors are drawn behind the grid contents.
        }

        if var cursorSmear {
            encoder.setRenderPipelineState(context.cursorSmearPipeline)
            encoder.setVertexBytes(
                &cursorSmear, length: MemoryLayout<cursor_smear_data>.stride,
                index: 1)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0,
                                   vertexCount: 4)
        }

        encoder.endEncoding()
        commandBuffer.addCompletedHandler { _ in
            frame.unlock()
        }
        commandBuffer.commit()
        commandBuffer.waitUntilScheduled()
        drawable.present()

        // An atlas overflow drew some glyphs blank, so draw again once room
        // is made. Not again until a frame fits: one needing more than the
        // whole atlas would overflow on every redraw.
        if context.glyphManager.evict() {
            if !redrewForOverflow {
                redrewForOverflow = true
                needsDisplay = true
            }
        } else {
            redrewForOverflow = false
        }
        return true
    }

    /// The cursor shape to draw this frame, or nil to draw no cursor. Inactive
    /// views always outline; a hidden or blinked-off cursor, or a visible preedit
    /// covering the insertion point, draws nothing.
    private func renderedCursorShape(grid: Grid, cursor: Cursor) -> CursorShape? {
        if grid.hideCursor || cursorOpacity <= 0 { return nil }
        if shouldSuppressNvimCursorForComposition() { return nil }
        if inactive { return .blockOutline }
        return cursor.shape
    }

    /// True while a visible preedit should hide Neovim's own cursor, or while the
    /// final preedit frame is held until the committing redraw lands.
    private func shouldSuppressNvimCursorForComposition() -> Bool {
        textInputCoordinator.suppressesNvimCursor ||
            compositionSession.awaitingCommitRedraw
    }

    private func makeLine(_ position: SIMD2<Int16>, _ color: RGBColor,
                          _ metrics: LineMetrics, count: UInt16 = 0,
                          opacity: UInt8 = 255) -> line_data {
        let packed = (color.rgb & 0x00FF_FFFF) | (UInt32(opacity) << 24)
        return line_data(grid_position: position, color: packed,
                         ytranslate: metrics.ytranslate, period: metrics.period,
                         thickness: metrics.thickness, count: count,
                         style: metrics.style)
    }

    private func dimColor(_ foreground: RGBColor, _ background: RGBColor) -> RGBColor {
        RGBColor(
            red: UInt8((Int(foreground.red) + Int(background.red)) / 2),
            green: UInt8((Int(foreground.green) + Int(background.green)) / 2),
            blue: UInt8((Int(foreground.blue) + Int(background.blue)) / 2))
    }

    private func blendCursorColor(_ color: RGBColor,
                                  _ cursorColor: RGBColor) -> RGBColor {
        let opacity = min(max(cursorOpacity, 0), 1)
        func blend(_ first: UInt8, _ second: UInt8) -> UInt8 {
            let value = Float(first) + (Float(second) - Float(first)) * opacity
            return UInt8(clamping: Int(value.rounded()))
        }
        return RGBColor(red: blend(color.red, cursorColor.red),
                        green: blend(color.green, cursorColor.green),
                        blue: blend(color.blue, cursorColor.blue))
    }

    private func convertSize(from backing: NSSize) -> NSSize {
        convertFromBacking(backing)
    }

    // MARK: - Geometry

    /// The grid cell under a window-space point. May fall outside the grid.
    private func cellLocation(_ windowPoint: NSPoint) -> GridPoint {
        let viewPoint = convert(windowPoint, from: nil)
        return GridPoint(row: Int(floor(viewPoint.y / backingCellSize.height)),
                         column: Int(floor(viewPoint.x / backingCellSize.width)))
    }

    private func pointInGrid(_ point: GridPoint, _ size: GridSize) -> Bool {
        point.row >= 0 && point.row < size.height &&
            point.column >= 0 && point.column < size.width
    }

    /// Clamps a point into the grid, or nil if the grid is empty.
    private func clampToGrid(_ point: GridPoint, _ size: GridSize) -> GridPoint? {
        guard size.width > 0, size.height > 0 else { return nil }
        return GridPoint(row: min(max(point.row, 0), size.height - 1),
                         column: min(max(point.column, 0), size.width - 1))
    }

    // MARK: - Ligatures

    /// Applies the ligature setting, redrawing when it changed.
    func applyLigatureSettings() {
        let enabled = Settings.ligatures
        guard enabled != ligaturesEnabled else { return }
        ligaturesEnabled = enabled
        needsDisplay = true
    }

    // MARK: - Cursor trail

    /// Applies a changed strength by clearing an incompatible active trail.
    func applyCursorTrailSettings() {
        if cursorTrail?.duration != Settings.cursorTrailDuration {
            clearCursorTrail()
        }
    }

    private func updateCursorTrail(from previousGrid: Grid?, to newGrid: Grid,
                                   sizeChanged: Bool) {
        guard let duration = Settings.cursorTrailDuration,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            clearCursorTrail()
            return
        }
        guard !inactive, !sizeChanged,
              let previousGrid,
              previousGrid.size == newGrid.size,
              !previousGrid.hideCursor, !newGrid.hideCursor,
              !shouldSuppressNvimCursorForComposition() else {
            if sizeChanged || newGrid.hideCursor {
                clearCursorTrail()
            }
            return
        }

        let previous = previousGrid.cursor
        let current = newGrid.cursor
        // Neovim uses the bottom-left cell as a transient cursor location
        // during some full-screen UI transitions. It is not editor travel.
        let previousIsBottomLeft = CursorTrailGeometry.isBottomLeft(
            row: previous.row, column: previous.column,
            gridHeight: previousGrid.height)
        let currentIsBottomLeft = CursorTrailGeometry.isBottomLeft(
            row: current.row, column: current.column,
            gridHeight: newGrid.height)
        guard !previousIsBottomLeft, !currentIsBottomLeft else {
            clearCursorTrail()
            return
        }
        guard previous.row != current.row ||
                previous.column != current.column else {
            // A trail ends at the cursor it started for, so a reshaped
            // cursor ends it.
            if previous.shape != current.shape ||
                previous.width != current.width {
                clearCursorTrail()
            }
            return
        }

        let cellSize = CGSize(width: CGFloat(cellSizePixels.x),
                              height: CGFloat(cellSizePixels.y))
        let thickness = CGFloat(cursorLineThickness)
        let oldRect = CursorTrailGeometry.cursorRect(
            row: previous.row, column: previous.column,
            cellWidth: previous.width, shape: previous.shape,
            cellSize: cellSize, lineThickness: thickness,
            cursorHeight: CGFloat(cursorHeightPixels))
        let newRect = CursorTrailGeometry.cursorRect(
            row: current.row, column: current.column,
            cellWidth: current.width, shape: current.shape,
            cellSize: cellSize, lineThickness: thickness,
            cursorHeight: CGFloat(cursorHeightPixels))
        // A trail always ends at the cursor, so a short move ends any trail.
        guard hypot(newRect.midX - oldRect.midX, newRect.midY - oldRect.midY)
                > CursorTrailGeometry.minimumTravel * cellSize.height else {
            clearCursorTrail()
            return
        }

        let now = CACurrentMediaTime()
        cursorTrail = CursorTrailState(
            previous: oldRect, current: newRect, color: current.background,
            duration: duration, startTime: now, frameTime: now)
        startCursorTrailDisplayLink()
        needsDisplay = true
    }

    private func startCursorTrailDisplayLink() {
        guard cursorTrailDisplayLink == nil else { return }
        let link = displayLink(
            target: cursorTrailDisplayLinkTarget,
            selector: #selector(CursorTrailDisplayLinkTarget.frame(_:)))
        link.add(to: .main, forMode: .common)
        cursorTrailDisplayLink = link
    }

    fileprivate func cursorTrailFrame(_ link: CADisplayLink) {
        guard cursorTrail != nil else {
            stopCursorTrailDisplayLink()
            return
        }
        cursorTrail?.frameTime = link.targetTimestamp
        if let cursorTrail, cursorTrail.progress >= 1 {
            self.cursorTrail = nil
            stopCursorTrailDisplayLink()
        }
        needsDisplay = true
    }

    private func stopCursorTrailDisplayLink() {
        cursorTrailDisplayLink?.invalidate()
        cursorTrailDisplayLink = nil
    }

    private func clearCursorTrail() {
        let wasActive = cursorTrail != nil
        cursorTrail = nil
        stopCursorTrailDisplayLink()
        if wasActive { needsDisplay = true }
    }

    private func cursorSmearData() -> cursor_smear_data? {
        guard var trail = cursorTrail else { return nil }
        // A redraw outside the display link, such as a grid flush or a
        // window returning while the link is paused, would otherwise show a
        // stale frame time.
        trail.frameTime = max(trail.frameTime, CACurrentMediaTime())

        func vector(_ rect: CGRect) -> SIMD4<Float> {
            SIMD4(Float(rect.minX), Float(rect.minY), Float(rect.width),
                  Float(rect.height))
        }

        return cursor_smear_data(
            previous_cursor: vector(trail.previous),
            current_cursor: vector(trail.current),
            color: trail.color.opaque,
            progress: trail.progress)
    }

    // MARK: - First responder

    override var acceptsFirstResponder: Bool { true }

    // MARK: - Edit menu actions

    // Neovim's current mode, from the latest grid snapshot. The mode drives the
    // clipboard actions and their menu-item enablement; it is already carried on
    // every flush for the cursor shape, so no separate query is needed.
    private var currentMode: UIMode { grid?.modeState.semantic ?? .normal }

    // These route through the `+` register (via the clipboard provider) so the
    // Vim register type survives a copy-then-paste. Raw control bytes: CTRL-C
    // `\u{03}`, CTRL-G `\u{07}`, CTRL-O `\u{0f}`, CTRL-R `\u{12}`, CTRL-W
    // `\u{17}`.

    @objc func copy(_ sender: Any?) {
        switch currentMode {
        case .visual: sendFeedkeys?("\"+y")
        case .select: sendFeedkeys?("\u{0f}\"+ygv\u{07}")
        default: NSSound.beep()
        }
    }

    @objc func cut(_ sender: Any?) {
        switch currentMode {
        case .visual: sendFeedkeys?("\"+x")
        case .select: sendFeedkeys?("\u{0f}\"+x")
        default: NSSound.beep()
        }
    }

    @objc func undo(_ sender: Any?) {
        guard let sendUndoRedo else {
            NSSound.beep()
            return
        }
        sendUndoRedo(.undo) { [weak self] outcome in
            guard self != nil, outcome != .changed else { return }
            NSSound.beep()
        }
    }

    @objc func redo(_ sender: Any?) {
        guard let sendUndoRedo else {
            NSSound.beep()
            return
        }
        sendUndoRedo(.redo) { [weak self] outcome in
            guard self != nil, outcome != .changed else { return }
            NSSound.beep()
        }
    }

    @objc func paste(_ sender: Any?) {
        switch Clipboard.contentForPaste() {
        case .none:
            NSSound.beep()
        case .plainText(let text):
            // Text from another app has no register type; paste it directly.
            sendPaste?(text)
        case .vimRegister:
            // Read the `+` register so its register type is preserved.
            switch currentMode {
            case .normal: sendFeedkeys?("\"+gP")
            case .visual: sendFeedkeys?("\"+P")
            case .select: sendFeedkeys?("\u{0f}\"+P")
            case .insert, .replace, .virtualReplace: sendFeedkeys?("\u{12}\u{0f}+")
            case .commandLine: sendFeedkeys?("\u{12}+")
            case .terminal: sendFeedkeys?("\u{17}\"+")
            default: sendFeedkeys?("\u{03}\"+gP")  // operator-pending, etc.
            }
        }
    }

    override func selectAll(_ sender: Any?) {
        switch currentMode {
        case .normal: sendFeedkeys?("ggVG")
        case .visual, .commandLine: sendFeedkeys?("\u{03}ggVG")
        case .insert, .replace, .virtualReplace:
            sendFeedkeys?("\u{0f}gg\u{0f}VG")
        case .select: sendFeedkeys?("\u{03}gggH\u{0f}G")
        default: NSSound.beep()
        }
    }

    // Like Undo, the Find actions check Neovim's mode when they run, after
    // any keys typed before them, rather than this snapshot's, so they stay
    // enabled.
    override func performTextFinderAction(_ sender: Any?) {
        let tag = (sender as? NSValidatedUserInterfaceItem)?.tag ?? 0
        switch NSTextFinder.Action(rawValue: tag) {
        case .nextMatch?, .previousMatch?:
            findNext?(tag == NSTextFinder.Action.nextMatch.rawValue)
        case .setSearchString?:
            useSelectionForFind?()
        default:
            NSSound.beep()
        }
    }

    func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(copy(_:)), #selector(cut(_:)):
            // Copy and cut only act on a selection.
            return currentMode == .visual || currentMode == .select
        case #selector(paste(_:)):
            return Clipboard.contentForPaste() != .none
        case #selector(performTextFinderAction(_:)):
            switch NSTextFinder.Action(rawValue: item.tag) {
            case .nextMatch?, .previousMatch?, .setSearchString?: return true
            default: return false
            }
        default:
            return true
        }
    }

    // MARK: - Key input

    override func keyDown(with event: NSEvent) {
        handleKeyDown(event, keyEvent: makeKeyboardEvent(event))
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let keyEvent = makeKeyboardEvent(event)
        let menuOwnsEvent = Self.menuContainsKeyEquivalent(NSApp.mainMenu, event)
        // A menu is about to run its action, so commit any preedit first rather
        // than leaving it stranded.
        if event.type == .keyDown, menuOwnsEvent, textInputCoordinator.isActive {
            textInputCoordinator.commitForExternalAction(inputContext: inputContext)
        }
        let action = arbitrateKeyEquivalent(
            isKeyDown: event.type == .keyDown,
            hasEnabledMenuEquivalent: menuOwnsEvent,
            keyEquivalentCharacters: event.charactersIgnoringModifiers ?? "",
            event: keyEvent)
        if action == .forwardToKeyDown {
            handleKeyDown(event, keyEvent: keyEvent)
            return true
        }
        return false
    }

    private func handleKeyDown(_ event: NSEvent, keyEvent: KeyboardEvent) {
        if grid?.mouseHide ?? true { NSCursor.setHiddenUntilMouseMoves(true) }
        let wasComposing = textInputCoordinator.isActive
        // Dead-key Delete must cancel before Cocoa sees it: keyboard-layout
        // input otherwise commits the standalone accent. IME Delete stays
        // Cocoa-owned so it can edit the provisional string.
        if wasComposing, textInputCoordinator.shouldCancelDeleteBeforeCocoa(),
           keyEvent.named == .backspace || keyEvent.named == .deleteForward {
            textInputCoordinator.cancel(inputContext: inputContext)
            compositionStateDidChange()
            return
        }

        // A Meta key is a command, not text. Like a menu shortcut, it commits
        // a pending accent or IME phrase instead of combining with it.
        if wasComposing, keyEvent.optionIsMeta {
            textInputCoordinator.commitForExternalAction(
                inputContext: inputContext)
            compositionStateDidChange()
        }

        let mode = grid?.textEntryMode ?? .directNeovim
        if shouldOfferToCocoa(mode: mode, compositionActive: wasComposing,
                              event: keyEvent) {
            textInputCoordinator.beginInputContextEvent()
            // handleEvent may synchronously call back into this view's
            // NSTextInputClient methods before it returns.
            let handled = inputContext?.handleEvent(event) ?? false
            let deleteKey = keyEvent.named == .backspace ||
                            keyEvent.named == .deleteForward
            let result = textInputCoordinator.finishInputContextEvent(
                handled: handled, escape: keyEvent.named == .escape,
                deleteKey: deleteKey)
            switch result {
            case .consume:
                return
            case .routeToNeovim:
                break
            case .commitAndConsume:
                textInputCoordinator.commit()
                compositionStateDidChange()
                return
            case .commitAndRouteToNeovim:
                textInputCoordinator.commit()
                compositionStateDidChange()
            case .cancelAndConsume:
                textInputCoordinator.cancel(inputContext: inputContext)
                compositionStateDidChange()
                return
            }
        }

        let input = routeKeyEvent(keyEvent)
        if !input.isEmpty { sendInput?(input) }
    }

    /// Builds a normalized keyboard event from an `NSEvent`.
    private func makeKeyboardEvent(_ event: NSEvent) -> KeyboardEvent {
        let flags = event.modifierFlags
        let code = event.keyCode
        var resolved = event.charactersIgnoringModifiers ?? ""
        let needsUnmodified =
            flags.contains(.command) || flags.contains(.control)
        var unmodified = ""

        // Chords on a layout that is not ASCII-capable read its Command map.
        if needsUnmodified, let layout = Self.commandMapLayout() {
            let map = Self.commandMap(code, shift: flags.contains(.shift),
                                      in: layout)
            let keys = commandMapChordKeys(
                base: map.base, shifted: map.shifted,
                unmodified: Self.unmodifiedKeyCharacters(code),
                resolved: resolved)
            unmodified = keys.key
            resolved = keys.resolved
        } else if needsUnmodified {
            unmodified = Self.unmodifiedKeyCharacters(code)
        }

        var result = KeyboardEvent(
            keyCode: event.keyCode,
            characters: event.characters ?? "",
            keyCharacters: unmodified,
            resolvedKeyCharacters: resolved,
            modifierKeys: KeyModifiers(
                shift: flags.contains(.shift),
                control: flags.contains(.control),
                option: flags.contains(.option),
                command: flags.contains(.command)),
            named: Self.namedKey(event.keyCode),
            physical: Self.physicalKey(event.keyCode),
            keypad: Self.isKeypadKey(event.keyCode),
            capsLock: flags.contains(.capsLock),
            isRepeat: event.isARepeat)
        setOptionSides(&result, rawFlags: UInt(flags.rawValue))
        // Reads the setting only when it can matter.
        if flags.contains(.option) {
            let setting = Settings.optionAsMeta
            // A Meta key reads the Command map before the Meta check, which
            // the layout's own key can fail: Devanagari z types nothing.
            if !needsUnmodified, result.named == nil,
               optionSideActsAsMeta(result, setting),
               let layout = Self.commandMapLayout() {
                let map = Self.commandMap(code, shift: flags.contains(.shift),
                                          in: layout)
                result.resolvedKeyCharacters = commandMapResolvedKey(
                    base: map.base, shifted: map.shifted, resolved: resolved)
            }
            result.optionIsMeta = optionActsAsMeta(result, setting)
        }
        return result
    }

    /// What a key gives with Command and, when Shift is held, with
    /// Command-Shift.
    private static func commandMap(
        _ code: UInt16, shift: Bool, in layout: TISInputSource
    ) -> (base: String, shifted: String?) {
        (commandMapCharacters(code, shift: false, in: layout),
         shift ? commandMapCharacters(code, shift: true, in: layout) : nil)
    }

    /// The unshifted, layout-resolved characters for a key code, obtained from
    /// a synthetic modifier-free event. Only the Command/Control routing path
    /// needs it, so it is computed lazily.
    private static func unmodifiedKeyCharacters(_ keyCode: UInt16) -> String {
        guard let cgEvent = CGEvent(keyboardEventSource: nil,
                                    virtualKey: keyCode, keyDown: true) else {
            return ""
        }
        cgEvent.flags = []
        guard let event = NSEvent(cgEvent: cgEvent) else { return "" }
        return (event.charactersIgnoringModifiers ?? "").lowercased()
    }

    /// The current keyboard layout when it is not ASCII-capable, such as
    /// Russian or Greek. ASCII-capable layouts, Latin ones included, return
    /// nil and keep their own characters in chords.
    private static func commandMapLayout() -> TISInputSource? {
        guard let unmanaged = TISCopyCurrentKeyboardLayoutInputSource() else {
            return nil
        }
        let source = unmanaged.takeRetainedValue()
        return isASCIICapable(source) ? nil : source
    }

    private static func namedKey(_ code: UInt16) -> NamedKey? {
        switch Int(code) {
        case kVK_Return:        return .carriageReturn
        // Its text is ETX, which Neovim would read as Ctrl-C.
        case kVK_ANSI_KeypadEnter: return .keypadEnter
        case kVK_Tab:           return .tab
        case kVK_Space:         return .space
        case kVK_Delete:        return .backspace
        case kVK_ForwardDelete: return .deleteForward
        case kVK_Escape:        return .escape
        // macOS reports Insert-labelled external keys as kVK_Help too, so there
        // is no distinct Insert mapping available here.
        case kVK_Help:          return .help
        case kVK_Home:          return .home
        case kVK_End:           return .end
        case kVK_PageUp:        return .pageUp
        case kVK_PageDown:      return .pageDown
        case kVK_LeftArrow:     return .left
        case kVK_RightArrow:    return .right
        case kVK_UpArrow:       return .up
        case kVK_DownArrow:     return .down
        case kVK_VolumeUp:      return .volumeUp
        case kVK_VolumeDown:    return .volumeDown
        case kVK_Mute:          return .mute
        case kVK_F1:  return .f1;  case kVK_F2:  return .f2;  case kVK_F3:  return .f3
        case kVK_F4:  return .f4;  case kVK_F5:  return .f5;  case kVK_F6:  return .f6
        case kVK_F7:  return .f7;  case kVK_F8:  return .f8;  case kVK_F9:  return .f9
        case kVK_F10: return .f10; case kVK_F11: return .f11; case kVK_F12: return .f12
        case kVK_F13: return .f13; case kVK_F14: return .f14; case kVK_F15: return .f15
        case kVK_F16: return .f16; case kVK_F17: return .f17; case kVK_F18: return .f18
        case kVK_F19: return .f19; case kVK_F20: return .f20
        default: return nil
        }
    }

    private static func physicalKey(_ code: UInt16) -> PhysicalKey {
        switch Int(code) {
        case kVK_ANSI_2:      return .digit2
        case kVK_ANSI_6:      return .digit6
        case kVK_ANSI_Minus:  return .minus
        case kVK_ANSI_Period: return .period
        default:              return .other
        }
    }

    private static func isKeypadKey(_ code: UInt16) -> Bool {
        switch Int(code) {
        case kVK_ANSI_Keypad0, kVK_ANSI_Keypad1, kVK_ANSI_Keypad2,
             kVK_ANSI_Keypad3, kVK_ANSI_Keypad4, kVK_ANSI_Keypad5,
             kVK_ANSI_Keypad6, kVK_ANSI_Keypad7, kVK_ANSI_Keypad8,
             kVK_ANSI_Keypad9, kVK_ANSI_KeypadDecimal,
             kVK_ANSI_KeypadMultiply, kVK_ANSI_KeypadPlus,
             kVK_ANSI_KeypadClear, kVK_ANSI_KeypadDivide,
             kVK_ANSI_KeypadEnter, kVK_ANSI_KeypadMinus,
             kVK_ANSI_KeypadEquals, kVK_JIS_KeypadComma:
            return true
        default:
            return false
        }
    }

    /// Whether the main menu has an enabled item whose key equivalent matches
    /// the event, so AppKit should own it rather than routing it to Neovim.
    private static func menuContainsKeyEquivalent(_ menu: NSMenu?,
                                                  _ event: NSEvent) -> Bool {
        guard let menu else { return false }
        let mask: NSEvent.ModifierFlags = [.shift, .control, .option, .command]
        let eventFlags = event.modifierFlags.intersection(mask)
        guard let characters = event.charactersIgnoringModifiers,
              !characters.isEmpty else { return false }

        for item in menu.items {
            if let submenu = item.submenu,
               menuContainsKeyEquivalent(submenu, event) {
                return true
            }
            guard item.isEnabled, item.action != nil,
                  !item.keyEquivalent.isEmpty else { continue }
            if item.keyEquivalentModifierMask.intersection(mask) != eventFlags {
                continue
            }
            if item.keyEquivalent.caseInsensitiveCompare(characters) == .orderedSame {
                return true
            }
        }
        return false
    }

    // MARK: - Mouse input

    /// Indexed by AppKit's button number. Buttons 3 and 4 are back and
    /// forward, which Neovim calls X1 and X2.
    private static let mouseButtonNames = ["left", "right", "middle", "x1", "x2"]

    /// Vim-notation modifier prefix for a mouse event, e.g. `S-C-`.
    private func mouseModifiers(_ flags: NSEvent.ModifierFlags) -> String {
        var result = ""
        if flags.contains(.shift)   { result += "S-" }
        if flags.contains(.command) { result += "D-" }
        if flags.contains(.control) { result += "C-" }
        if flags.contains(.option)  { result += "M-" }
        return result
    }

    /// True when Command is the only modifier held, which marks a link
    /// click. Caps Lock and Fn are ignored.
    private static func isCommandOnly(_ flags: NSEvent.ModifierFlags) -> Bool {
        flags.intersection([.shift, .control, .option, .command]) == .command
    }

    private func mousePress(_ event: NSEvent, button: Int) {
        // A button Neovim has no name for is dropped.
        guard mouseState.indices.contains(button) else { return }
        let location = cellLocation(event.locationInWindow)
        guard let grid, pointInGrid(location, grid.size) else {
            mouseState[button] = MousePress(origin: nil)
            return
        }
        // A Command-click on a link opens it and is not sent to Neovim, so
        // its drag and release are dropped too. Only the first click of a
        // double-click opens it.
        if button == 0, Self.isCommandOnly(event.modifierFlags),
           let url = grid.link(location.row, location.column) {
            mouseState[button] = MousePress(origin: nil)
            if event.clickCount == 1 { openLink?(url) }
            return
        }
        mouseState[button] = MousePress(origin: location)
        sendMouse?(Self.mouseButtonNames[button], "press",
                   mouseModifiers(event.modifierFlags),
                   location.row, location.column)
    }

    private func mouseDrag(_ event: NSEvent, button: Int) {
        guard mouseState.indices.contains(button),
              mouseState[button].origin != nil else { return }
        // Unclamped: a drag past an edge yields an out-of-grid cell, which
        // Neovim reads as a request to scroll the window in that direction.
        mouseState[button].location = cellLocation(event.locationInWindow)
        mouseState[button].modifiers = mouseModifiers(event.modifierFlags)
        if !mouseState[button].isDragging {
            mouseState[button].isDragging = true
            draggingButtons += 1
            startDragTimer()
        }
        sendDrag(button: button)
    }

    private func mouseRelease(_ event: NSEvent, button: Int) {
        guard mouseState.indices.contains(button),
              mouseState[button].origin != nil else { return }
        let wasDragging = mouseState[button].isDragging
        mouseState[button] = MousePress(origin: nil)
        if wasDragging {
            draggingButtons -= 1
            if draggingButtons == 0 { stopDragTimer() }
        }
        guard let grid,
              let location = clampToGrid(cellLocation(event.locationInWindow),
                                         grid.size) else { return }
        sendMouse?(Self.mouseButtonNames[button], "release",
                   mouseModifiers(event.modifierFlags),
                   location.row, location.column)
    }

    /// Sends a button's most recent drag, used both by the live drag handler and
    /// the resend timer.
    private func sendDrag(button: Int) {
        let state = mouseState[button]
        sendMouse?(Self.mouseButtonNames[button], "drag", state.modifiers,
                   state.location.row, state.location.column)
    }

    /// Starts the drag-resend timer if it is not already running.
    private func startDragTimer() {
        guard dragTimer == nil else { return }
        let interval = DispatchTimeInterval.nanoseconds(1_000_000_000 / Self.dragResendHz)
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + interval, repeating: interval,
                       leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                for button in self.mouseState.indices
                where self.mouseState[button].isDragging {
                    self.sendDrag(button: button)
                }
            }
        }
        timer.resume()
        dragTimer = timer
    }

    private func stopDragTimer() {
        dragTimer?.cancel()
        dragTimer = nil
    }

    override func mouseDown(with event: NSEvent) { mousePress(event, button: 0) }
    override func mouseDragged(with event: NSEvent) { mouseDrag(event, button: 0) }
    override func mouseUp(with event: NSEvent) { mouseRelease(event, button: 0) }

    override func rightMouseDown(with event: NSEvent) { mousePress(event, button: 1) }
    override func rightMouseDragged(with event: NSEvent) { mouseDrag(event, button: 1) }
    override func rightMouseUp(with event: NSEvent) { mouseRelease(event, button: 1) }

    override func otherMouseDown(with event: NSEvent) {
        mousePress(event, button: event.buttonNumber)
    }
    override func otherMouseDragged(with event: NSEvent) {
        mouseDrag(event, button: event.buttonNumber)
    }
    override func otherMouseUp(with event: NSEvent) {
        mouseRelease(event, button: event.buttonNumber)
    }

    override func scrollWheel(with event: NSEvent) {
        guard let grid else { return }
        let location = cellLocation(event.locationInWindow)
        guard pointInGrid(location, grid.size) else { return }

        var flags = event.modifierFlags
        var deltaX = event.scrollingDeltaX
        var deltaY = event.scrollingDeltaY

        if event.hasPreciseScrollingDeltas {
            let cell = backingCellSize
            if event.phase == .began { scrollAccumulator.reset() }

            let cells = scrollAccumulator.cells(
                adding: SIMD2(deltaX, deltaY),
                cellSize: SIMD2(cell.width, cell.height))
            deltaX = cells.x
            deltaY = cells.y
        } else {
            // A real scroll wheel: Shift flips the axis, so ignore it, and clamp
            // each notch to a single line.
            flags.remove(.shift)
            deltaY = deltaY > 0 ? 1 : (deltaY < 0 ? -1 : 0)
            deltaX = deltaX > 0 ? 1 : (deltaX < 0 ? -1 : 0)
        }

        let modifiers = mouseModifiers(flags)
        emitScroll(count: Int(abs(deltaY)),
                   direction: deltaY > 0 ? "up" : "down",
                   modifiers: modifiers, location: location, active: deltaY != 0)
        emitScroll(count: Int(abs(deltaX)),
                   direction: deltaX > 0 ? "left" : "right",
                   modifiers: modifiers, location: location, active: deltaX != 0)
    }

    private func emitScroll(count: Int, direction: String, modifiers: String,
                            location: GridPoint, active: Bool) {
        guard active else { return }
        for _ in 0..<count {
            sendMouse?("wheel", direction, modifiers, location.row, location.column)
        }
    }

    // MARK: - Mouse cursor

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow,
                      .inVisibleRect],
            owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        updateMouseCursor(event.locationInWindow, event.modifierFlags)
        guard let grid else {
            mouseMoveTracker.reset()
            return
        }
        let location = cellLocation(event.locationInWindow)
        let inGrid = pointInGrid(location, grid.size) ? location : nil
        let modifiers = mouseModifiers(event.modifierFlags)
        guard mouseMoveTracker.shouldSend(
                  location: inGrid, modifiers: modifiers,
                  enabled: grid.mouseMoveEvent) else { return }
        sendMouse?("move", "", modifiers, location.row, location.column)
    }

    override func mouseExited(with event: NSEvent) {
        mouseMoveTracker.reset()
        NSCursor.arrow.set()
    }

    /// Pressing or releasing Command shows or hides the link cursor without
    /// waiting for the mouse to move.
    override func flagsChanged(with event: NSEvent) {
        if let point = window?.mouseLocationOutsideOfEventStream,
           bounds.contains(convert(point, from: nil)) {
            updateMouseCursor(point, event.modifierFlags)
        }
        super.flagsChanged(with: event)
    }

    /// Sets a context-sensitive mouse cursor: a pointing hand over a link
    /// while only Command is held, a resize cursor over a window separator or
    /// status line, an arrow over the tab line, and an I-beam where the
    /// editor accepts text input.
    private func updateMouseCursor(_ windowPoint: NSPoint,
                                   _ flags: NSEvent.ModifierFlags) {
        guard let grid else { return }
        guard Settings.contextSensitiveCursor else {
            NSCursor.arrow.set()
            return
        }
        let size = grid.size
        let cell = cellLocation(windowPoint)
        guard pointInGrid(cell, size) else {
            NSCursor.arrow.set()
            return
        }

        let group = grid.pointerStyle(cell.row, cell.column)
        // The last row is always the command line — never show resize there.
        let isResizable = cell.row < size.height - 1
        let isTabline = cell.row == 0 && group.contains(.tabline)
        let isSeparator = grid.isVerticalSeparatorChar(cell.row, cell.column) &&
            group.contains(.separator)

        if Self.isCommandOnly(flags),
           grid.link(cell.row, cell.column) != nil {
            NSCursor.pointingHand.set()
        } else if isTabline {
            NSCursor.arrow.set()
        } else if isResizable && isSeparator {
            NSCursor.resizeLeftRight.set()
        } else if isResizable && group.contains(.statusLine) {
            NSCursor.resizeUpDown.set()
        } else if grid.acceptsTextInput {
            NSCursor.iBeam.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    // MARK: - Text input (NSTextInputClient)

    func insertText(_ string: Any, replacementRange: NSRange) {
        textInputCoordinator.insertText(string, replacementRange: replacementRange)
        compositionStateDidChange()
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange,
                       replacementRange: NSRange) {
        textInputCoordinator.setMarkedText(string, selectedRange: selectedRange,
                                           replacementRange: replacementRange)
        compositionStateDidChange()
    }

    func unmarkText() {
        textInputCoordinator.unmarkText()
        compositionStateDidChange()
    }

    func hasMarkedText() -> Bool { textInputCoordinator.hasMarkedText() }
    func markedRange() -> NSRange { textInputCoordinator.markedRange() }
    func selectedRange() -> NSRange { textInputCoordinator.selectedRange() }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }

    func attributedSubstring(forProposedRange range: NSRange,
                             actualRange: NSRangePointer?) -> NSAttributedString? {
        textInputCoordinator.attributedSubstring(forProposedRange: range,
                                                  actualRange: actualRange)
    }

    override func doCommand(by selector: Selector) {
        textInputCoordinator.doCommandBySelector(selector, inputContext: inputContext)
    }

    func characterIndex(for point: NSPoint) -> Int {
        guard compositionRender.valid, let window else { return NSNotFound }
        // Map a screen point to a UTF-16 index in the marked string. The render
        // cache holds each visible marked grapheme's cell span and UTF-16 range,
        // so double-width and surrogate-pair graphemes are never split.
        let windowPoint = window.convertPoint(fromScreen: point)
        let viewPoint = convert(windowPoint, from: nil)
        let col = Int(floor(viewPoint.x / backingCellSize.width))
        let row = Int(floor(viewPoint.y / backingCellSize.height))
        for entry in compositionRender.cells {
            guard entry.marked, entry.utf16Range.location != NSNotFound,
                  row == Int(entry.position.y), col >= Int(entry.position.x),
                  col < Int(entry.position.x) + entry.cell.width else { continue }
            let midpoint = (Double(entry.position.x) + Double(entry.cell.width) * 0.5)
                * Double(backingCellSize.width)
            return Double(viewPoint.x) < midpoint
                ? entry.utf16Range.location : NSMaxRange(entry.utf16Range)
        }
        return NSNotFound
    }

    func firstRect(forCharacterRange range: NSRange,
                   actualRange: NSRangePointer?) -> NSRect {
        // Candidate windows follow Cocoa UTF-16 ranges, but the visible preedit
        // is synthetic grid cells. Prefer the rendered marked-cell mapping and
        // fall back to the Neovim cursor when the range is not visible.
        if compositionRender.valid, let window, range.location != NSNotFound {
            for entry in compositionRender.cells {
                guard entry.marked,
                      entry.utf16Range.location != NSNotFound else { continue }
                let insertionAtEnd = range.length == 0 &&
                    range.location == NSMaxRange(entry.utf16Range)
                if !insertionAtEnd,
                   !NSLocationInRange(range.location, entry.utf16Range) { continue }
                var x = Double(entry.position.x) * Double(backingCellSize.width)
                if insertionAtEnd {
                    x += Double(entry.cell.width) * Double(backingCellSize.width)
                }
                let viewRect = NSRect(
                    x: x, y: Double(entry.position.y) * Double(backingCellSize.height),
                    width: insertionAtEnd
                        ? 1 : Double(entry.cell.width) * Double(backingCellSize.width),
                    height: Double(backingCellSize.height))
                actualRange?.pointee = range.length > 0
                    ? entry.utf16Range : NSRange(location: range.location, length: 0)
                return window.convertToScreen(convert(viewRect, to: nil))
            }
        }
        actualRange?.pointee = NSRange(location: 0, length: 0)
        guard let window else { return .zero }
        guard let grid, backingCellSize.width > 0, backingCellSize.height > 0,
              grid.width > 0, grid.height > 0 else {
            return window.convertToScreen(convert(NSRect.zero, to: nil))
        }
        let cursor = grid.cursor
        let col = min(cursor.column, grid.width - 1)
        let row = min(cursor.row, grid.height - 1)
        let viewRect = NSRect(
            x: Double(col) * Double(backingCellSize.width),
            y: Double(row) * Double(backingCellSize.height),
            width: Double(max(1, cursor.width)) * Double(backingCellSize.width),
            height: Double(backingCellSize.height))
        return window.convertToScreen(convert(viewRect, to: nil))
    }

    // MARK: - Composition support

    func commitCompositionString(_ text: String) {
        // Cocoa can commit the current dead-key composition and start a new
        // marked session in the same handleEvent transaction. Neovim cannot
        // redraw its cursor between those synchronous callbacks, so advance the
        // client-side anchor by the committed display width to avoid anchoring
        // the new preedit one transaction behind.
        if compositionSession.anchored, !text.isEmpty {
            compositionSession.awaitingCommitRedraw = true
            refreshCompositionWidthPolicy()
            let widthPolicy = compositionWidthPolicy
            var committedCells = 0
            for range in compositionClusters(text) {
                committedCells += compositionGraphemeWidth(
                    String(text[range]), widthPolicy)
            }
            let rightToLeft = compositionGeometry?.rightToLeft ?? false
            compositionSession.pendingAnchorAdvance +=
                rightToLeft ? -committedCells : committedCells
            // Clear the pending advance next runloop turn if no redraw used it.
            DispatchQueue.main.async { [weak self] in
                self?.compositionSession.pendingAnchorAdvance = 0
            }
            compositionSession.anchored = false
        }
        sendCommittedString(text)
    }

    private func sendCommittedString(_ text: String) {
        let operation = routeCommittedText(text)
        switch operation.transport {
        case .none: return
        case .input: sendInput?(operation.utf8)
        case .paste: sendPaste?(operation.utf8)
        }
    }

    private func refreshCompositionWidthPolicy() {
        guard let grid else { return }
        compositionWidthPolicy.ambiguousIsDouble = grid.ambiguousWidthDouble
        compositionWidthPolicy.emojiIsDouble = grid.emojiWidthDouble
    }

    /// Notes a change to the preedit state and relayouts, refreshing geometry
    /// when a fresh session needs its anchor bounds.
    private func compositionStateDidChange() {
        clearCursorTrail()
        if textInputCoordinator.isActive, !compositionSession.anchored {
            compositionGeometry = nil
            refreshCompositionGeometry()
        }
        updateCompositionLayout()
        restartBlink()
        needsDisplay = true
    }

    /// Relayouts against a safe fallback and refreshes geometry when the view's
    /// geometry changes underneath an active session.
    func textInputGeometryDidChange() {
        if textInputCoordinator?.isActive == true {
            compositionGeometry = nil
            if compositionRequest.pending {
                compositionRequest.generation += 1
                compositionRequest.pending = false
            }
            refreshCompositionGeometry()
        }
        updateCompositionLayout()
        inputContext?.invalidateCharacterCoordinates()
    }

    /// Fetches the window's editable-text geometry asynchronously. A generation
    /// number lets a later resize, split, or focus change invalidate an older
    /// request before its reply installs stale bounds.
    private func refreshCompositionGeometry() {
        guard textInputCoordinator.isActive, let fetch = fetchCompositionGeometry,
              !compositionRequest.pending else { return }
        compositionRequest.pending = true
        compositionRequest.generation += 1
        let generation = compositionRequest.generation
        Task { [weak self] in
            let geometry = await fetch()
            guard let self,
                  generation == self.compositionRequest.generation else { return }
            self.compositionRequest.pending = false
            if let geometry {
                self.compositionWidthPolicy.overrides = geometry.cellwidthOverrides
                self.compositionWidthPolicy.spacingMarksWiden =
                    geometry.spacingMarksWiden
            }
            self.compositionGeometry = geometry
            self.updateCompositionLayout()
        }
    }

    /// Rebuilds the preedit render cache from the marked string, the cached
    /// geometry, and the width policy, converting the pure layout result into
    /// synthetic cells.
    private func updateCompositionLayout() {
        guard textInputCoordinator != nil else { return }
        if !textInputCoordinator.isActive, compositionSession.awaitingCommitRedraw,
           compositionRender.valid {
            // Cocoa committed, but Neovim has not published the redraw yet.
            // Preserve the final preedit frame so displaced cells do not snap
            // back for a single frame.
            needsDisplay = true
            return
        }
        guard textInputCoordinator.isActive, let grid,
              grid.width > 0, grid.height > 0,
              backingCellSize.width > 0, backingCellSize.height > 0 else {
            compositionRender.cells.removeAll(keepingCapacity: true)
            compositionRender.valid = false
            compositionSession.anchored = false
            return
        }

        let cursor = grid.cursor
        if !compositionSession.anchored {
            // The first layout of a session captures the Neovim cursor as a
            // stable client-side anchor. Later redraws must not drag the preedit
            // unless a resize/reflow explicitly resets the session.
            compositionSession.anchor = GridPoint(
                row: cursor.row,
                column: cursor.column + compositionSession.pendingAnchorAdvance)
            compositionSession.pendingAnchorAdvance = 0
            compositionSession.anchored = true
        }

        let row = clampCompositionRow(compositionSession.anchor.row,
                                      gridHeight: grid.height)
        var left = 0
        var right = grid.width
        var geometryApplies = false
        var rightToLeft = false
        // Geometry is usable only while the anchor still falls in the editable
        // text rectangle. Otherwise use full-grid LTR overwrite fallback rather
        // than displacing cells with stale bounds.
        if let geometry = compositionGeometry,
           compositionSession.anchor.row >= Int(geometry.textRow),
           compositionSession.anchor.row < Int(geometry.textRow) + Int(geometry.textHeight),
           compositionSession.anchor.column >= Int(geometry.textCol),
           compositionSession.anchor.column < Int(geometry.textCol) + Int(geometry.textWidth) {
            left = max(0, Int(geometry.textCol))
            right = min(grid.width, Int(geometry.textCol) + Int(geometry.textWidth))
            geometryApplies = left < right
            rightToLeft = geometryApplies && geometry.rightToLeft
        }

        refreshCompositionWidthPolicy()
        let marked = textInputCoordinator.markedText?.string ?? ""
        struct Grapheme { var text: String; var range: NSRange; var width: Int }
        var graphemes: [Grapheme] = []
        for range in compositionClusters(marked) {
            let substring = String(marked[range])
            let nsRange = NSRange(range, in: marked)
            let width = compositionGraphemeWidth(substring, compositionWidthPolicy)
            graphemes.append(Grapheme(text: substring, range: nsRange, width: width))
        }

        let selection = textInputCoordinator.selectedRange()
        var input = CompositionLayoutInput()
        input.gridWidth = grid.width
        input.gridHeight = grid.height
        input.anchorRow = compositionSession.anchor.row
        input.anchorColumn = compositionSession.anchor.column
        input.textLeft = left
        input.textWidth = right - left
        input.geometryValid = geometryApplies
        input.rightToLeft = rightToLeft
        input.insertMode = grid.displacesForComposition
        input.selectionLocation = UInt32(selection.location)
        input.graphemes = graphemes.map {
            CompositionGrapheme(width: $0.width,
                                utf16Location: UInt32($0.range.location),
                                utf16Length: UInt32($0.range.length))
        }
        // Only valid LTR Insert-mode geometry can safely displace existing cells;
        // other cases render the preedit as an overwrite overlay.
        if input.geometryValid, input.insertMode, !rightToLeft {
            var col = min(max(compositionSession.anchor.column, left), right - 1)
            while col < right {
                let width = grid.cell(row, col).width
                input.sourceCells.append(CompositionSourceCell(column: col, width: width))
                col += width
            }
        }

        let layout = layoutComposition(input)

        var attributes = CellAttributes()
        let underCursor = grid.cell(row, layout.cursorColumn)
        attributes.foreground = underCursor.foreground
        attributes.background = underCursor.background
        attributes.special = underCursor.foreground
        attributes.flags = [.underline]

        compositionRender.cells.removeAll(keepingCapacity: true)
        compositionRender.row = layout.row
        compositionRender.clearStart = layout.clearStart
        compositionRender.clearEnd = layout.clearEnd
        compositionRender.background = attributes.background
        for placement in layout.placements {
            let position = SIMD2<Int16>(Int16(placement.column), Int16(layout.row))
            switch placement.kind {
            case .marked:
                let grapheme = graphemes[placement.sourceIndex]
                var cellAttributes = attributes
                if grapheme.width == 2 { cellAttributes.flags.insert(.doublewidth) }
                let cell = Cell(text: grapheme.text, attrs: cellAttributes)
                compositionRender.cells.append(CompositionRenderCell(
                    cell: cell, position: position, utf16Range: grapheme.range,
                    marked: true))
            case .displaced:
                let source = input.sourceCells[placement.sourceIndex]
                compositionRender.cells.append(CompositionRenderCell(
                    cell: grid.cell(layout.row, source.column), position: position,
                    utf16Range: NSRange(location: NSNotFound, length: 0),
                    marked: false))
            }
        }
        compositionRender.valid = true
        inputContext?.invalidateCharacterCoordinates()
        needsDisplay = true
    }

    // MARK: - Look Up

    /// Identifies the most recent gesture, so an earlier selection query that
    /// answers late is discarded instead of opening a stale popover.
    private var lookupRequestToken: UInt64 = 0

    /// The text baseline within a row, in the view's coordinate space. The
    /// popover's leader line points here, so it must match where the renderer
    /// puts the glyphs.
    private var lookupBaseline: CGFloat {
        convertFromBacking(NSSize(width: 0,
                                  height: CGFloat(baselineTranslate.y))).height
    }

    override func quickLook(with event: NSEvent) {
        lookupRequestToken &+= 1
        let token = lookupRequestToken
        let point = cellLocation(event.locationInWindow)
        guard let grid, LookupController.grid(grid, contains: point) else { return }

        // In Visual mode the selection is what the user is pointing at,
        // and only Neovim knows its text — a linewise or multi-line
        // selection covers more than the row under the pointer.
        if grid.isVisualMode {
            requestVisualLookup(at: point, token: token, gridTick: grid.tick)
            return
        }
        showRenderedLookup(at: point)
    }

    /// Looks up the word under the point, read straight from the drawn grid.
    private func showRenderedLookup(at point: GridPoint) {
        guard let result = lookupController.renderedLookup(
                at: point, in: grid, cellSize: backingCellSize,
                baseline: lookupBaseline) else { return }
        showDefinition(for: result.attributedString, at: result.anchorPoint)
    }

    /// Asks Neovim for the Visual selection and looks it up, anchored at its
    /// first cell. Nothing is shown if the gesture was superseded, the grid
    /// changed underneath, or the point turns out to be outside the selection.
    private func requestVisualLookup(at point: GridPoint, token: UInt64,
                                     gridTick: UInt64) {
        guard let fetch = fetchVisualSelection else { return }

        Task { [weak self] in
            let selection = await fetch()
            guard let self, let selection, self.lookupRequestToken == token,
                  let grid = self.grid, grid.tick == gridTick,
                  selection.contains(point) else { return }

            let cell = self.backingCellSize
            let baseline = self.lookupBaseline
            let anchor = self.lookupController.renderedLookup(
                at: selection.start, in: grid, cellSize: cell,
                baseline: baseline)?.anchorPoint
                ?? NSPoint(x: CGFloat(selection.start.column) * cell.width,
                           y: CGFloat(selection.start.row) * cell.height + baseline)

            self.showDefinition(
                for: self.lookupController.attributedString(selection.text),
                at: anchor)
        }
    }
}

extension RGBColor {
    /// The opaque AppKit color for these components, read as Display P3 when
    /// `p3Colors` is set and as sRGB otherwise.
    func nsColor(p3Colors: Bool) -> NSColor {
        let scale = CGFloat(1.0 / 255.0)
        let red = CGFloat(self.red) * scale
        let green = CGFloat(self.green) * scale
        let blue = CGFloat(self.blue) * scale
        return p3Colors
            ? NSColor(displayP3Red: red, green: green, blue: blue, alpha: 1)
            : NSColor(srgbRed: red, green: green, blue: blue, alpha: 1)
    }
}

/// Whether a keyboard layout types ASCII, as Latin layouts do. A layout
/// that does not say counts as ASCII-capable, which leaves its chords as
/// they were.
func isASCIICapable(_ source: TISInputSource) -> Bool {
    guard let raw = TISGetInputSourceProperty(
        source, kTISPropertyInputSourceIsASCIICapable) else { return true }
    let value = Unmanaged<CFTypeRef>.fromOpaque(raw).takeUnretainedValue()
    guard CFGetTypeID(value) == CFBooleanGetTypeID() else { return true }
    let flag = value as! CFBoolean
    return CFBooleanGetValue(flag)
}

/// What a key types with Command, and Shift if `shift`, held in a keyboard
/// layout, or an empty string when the layout has no key data or the key
/// types nothing. Dead keys give their own character rather than starting a
/// sequence.
func commandMapCharacters(_ keyCode: UInt16, shift: Bool,
                          in source: TISInputSource) -> String {
    guard let raw = TISGetInputSourceProperty(
        source, kTISPropertyUnicodeKeyLayoutData) else { return "" }
    let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue()
    guard CFDataGetLength(data) >= MemoryLayout<UCKeyboardLayout>.size,
          let bytes = CFDataGetBytePtr(data) else { return "" }
    let modifiers = (shift ? cmdKey | shiftKey : cmdKey) >> 8 & 0xFF
    var deadKeyState: UInt32 = 0
    var length = 0
    var characters = [UniChar](repeating: 0, count: 4)
    let status = bytes.withMemoryRebound(to: UCKeyboardLayout.self,
                                         capacity: 1) { layout in
        UCKeyTranslate(layout, keyCode, UInt16(kUCKeyActionDown),
                       UInt32(modifiers), UInt32(LMGetKbdType()),
                       OptionBits(kUCKeyTranslateNoDeadKeysMask),
                       &deadKeyState, characters.count, &length, &characters)
    }
    guard status == noErr else { return "" }
    return String(utf16CodeUnits: characters, count: length)
}
