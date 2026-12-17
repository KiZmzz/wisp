import AppKit
import Combine
import SwiftUI
import HubCore

enum EditorZoomMode: String, CaseIterable, Identifiable {
    case fitWindow
    case fitWidth
    case actualSize
    var id: String { rawValue }
}

@MainActor
final class AnnotationModel: ObservableObject {
    @Published private(set) var image: NSImage
    @Published private(set) var cgImage: CGImage
    @Published var zoomMode: EditorZoomMode
    let state: HubState
    let exporter: CaptureExporter
    let session: CaptureOverlaySession
    let sourceURL: URL?
    private let mosaicSlot = MosaicSlot()
    private var mosaicGeneration = 0
    var mosaicBank: MosaicBank? { mosaicSlot.bank }
    private(set) var openMainMs: Double = 0
    private(set) var didCrop = false
    private var undoStack: [EditorSnapshot] = []
    private var redoStack: [EditorSnapshot] = []
    private var cancellable: AnyCancellable?

    private struct EditorSnapshot {
        let cgImage: CGImage
        let image: NSImage
        let mosaic: MosaicBank?
        let marks: [Mark]
        let selection: UUID?
        let didCrop: Bool
    }

    init(image: NSImage, state: HubState, sourceURL: URL? = nil) {
        let openStart = CFAbsoluteTimeGetCurrent()
        let resolvedCG = Self.extractCGImage(from: image)
        let pixelSize = CGSize(width: resolvedCG.width, height: resolvedCG.height)
        self.cgImage = resolvedCG
        self.image = Self.makeNSImage(from: resolvedCG)
        self.state = state
        self.sourceURL = sourceURL
        self.exporter = CaptureExporter(state: state)
        self.zoomMode = pixelSize.height > pixelSize.width * 1.8 ? .fitWidth : .fitWindow

        let placeholder = OverlayScreen.placeholder(frame: CGRect(origin: .zero, size: pixelSize), scale: 1, primaryHeight: pixelSize.height)
        let session = CaptureOverlaySession(screens: [placeholder], state: state, mode: .area)
        session.activeIndex = 0
        session.selection = CGRect(origin: .zero, size: pixelSize)
        self.session = session

        session.onCheckpointOverride = { [weak self] in self?.checkpoint() }
        session.onUndoOverride = { [weak self] in self?.undoEdit() }
        session.onRedoOverride = { [weak self] in self?.redoEdit() }
        self.cancellable = session.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        scheduleMosaicRebuild(for: resolvedCG)
        self.openMainMs = (CFAbsoluteTimeGetCurrent() - openStart) * 1000
        PerfLog.since(openStart, "editor.open.main", "size=\(Int(pixelSize.width))x\(Int(pixelSize.height))")
    }

    var pixelSize: CGSize {
        CGSize(width: cgImage.width, height: cgImage.height)
    }

    var hasEdits: Bool {
        !session.marks.isEmpty || didCrop
    }

    var canUndo: Bool { session.canUndo }
    var canRedo: Bool { session.canRedo }

    private static func extractCGImage(from image: NSImage) -> CGImage {
        if let bitmapRep = image.representations.compactMap({ $0 as? NSBitmapImageRep }).max(by: { $0.pixelsWide * $0.pixelsHigh < $1.pixelsWide * $1.pixelsHigh }),
           let cg = bitmapRep.cgImage {
            return cg
        }
        if let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return cg
        }
        if let tiff = image.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff),
           let cg = rep.cgImage {
            return cg
        }
        let width = max(1, Int(image.size.width.rounded()))
        let height = max(1, Int(image.size.height.rounded()))
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return context.makeImage()!
    }

    nonisolated private static func makeNSImage(from cg: CGImage) -> NSImage {
        let size = CGSize(width: cg.width, height: cg.height)
        let rep = NSBitmapImageRep(cgImage: cg)
        rep.size = size
        let result = NSImage(size: size)
        result.addRepresentation(rep)
        return result
    }

    private func scheduleMosaicRebuild(for targetCG: CGImage) {
        mosaicGeneration += 1
        let gen = mosaicGeneration
        mosaicSlot.store(nil)
        let slot = mosaicSlot
        Task { [weak self] in
            let built = await Task.detached(priority: .utility) {
                let started = CFAbsoluteTimeGetCurrent()
                let bank = MosaicBank.make(from: targetCG)
                PerfLog.since(started, "editor.mosaic.bg", "size=\(targetCG.width)x\(targetCG.height)")
                return bank
            }.value
            guard let self, self.mosaicGeneration == gen else { return }
            slot.store(built)
            if self.session.marks.contains(where: { $0.tool == .mosaic }) || self.session.draft?.tool == .mosaic {
                self.objectWillChange.send()
            }
        }
    }

    private func snapshot() -> EditorSnapshot {
        EditorSnapshot(cgImage: cgImage, image: image, mosaic: mosaicBank, marks: session.marks, selection: session.selectedMarkID, didCrop: didCrop)
    }

    private func syncHistoryFlags() {
        session.setExternalHistoryState(canUndo: !undoStack.isEmpty, canRedo: !redoStack.isEmpty)
    }

    func checkpoint() {
        undoStack.append(snapshot())
        if undoStack.count > 60 { undoStack.removeFirst() }
        redoStack.removeAll()
        syncHistoryFlags()
    }

    func undoEdit() {
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(snapshot())
        restore(previous)
        syncHistoryFlags()
    }

    func redoEdit() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(snapshot())
        restore(next)
        syncHistoryFlags()
    }

    private func restore(_ snap: EditorSnapshot) {
        let imageChanged = (snap.cgImage.width != cgImage.width || snap.cgImage.height != cgImage.height || snap.cgImage !== cgImage)
        cgImage = snap.cgImage
        image = snap.image
        didCrop = snap.didCrop
        session.marks = snap.marks
        session.selectedMarkID = snap.selection
        session.draft = nil
        session.editingMarkID = nil
        session.selection = CGRect(origin: .zero, size: pixelSize)
        if imageChanged {
            if let cached = snap.mosaic {
                mosaicGeneration += 1
                mosaicSlot.store(cached)
            } else {
                scheduleMosaicRebuild(for: snap.cgImage)
            }
        }
    }

    func applyCrop(_ rect: CGRect) {
        let box = rect.intersection(CGRect(origin: .zero, size: pixelSize)).integral
        guard box.width > 4, box.height > 4 else { return }
        let topDownCrop = CGRect(x: box.minX, y: pixelSize.height - box.maxY, width: box.width, height: box.height)
        guard let cropped = cgImage.cropping(to: topDownCrop) else { return }
        checkpoint()
        let cropBounds = CGRect(origin: .zero, size: box.size)
        let translatedMarks: [Mark] = session.marks.compactMap { mark in
            var copy = mark
            copy.move(by: CGSize(width: -box.minX, height: -box.minY))
            return copy.bounds.intersects(cropBounds) ? copy : nil
        }
        cgImage = cropped
        image = Self.makeNSImage(from: cropped)
        didCrop = true
        session.marks = translatedMarks
        session.selectedMarkID = nil
        session.draft = nil
        session.selection = CGRect(origin: .zero, size: pixelSize)
        session.chooseTool(.select)
        scheduleMosaicRebuild(for: cropped)
    }

    nonisolated static func compositeCGImage(base: CGImage, marks: [Mark], mosaic: MosaicBank?) -> CGImage {
        guard !marks.isEmpty else { return base }
        let started = CFAbsoluteTimeGetCurrent()
        let width = base.width
        let height = base.height
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { return base }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        let resolvedMosaic: MosaicBank?
        if marks.contains(where: { $0.tool == .mosaic }) {
            resolvedMosaic = mosaic ?? MosaicBank.make(from: base)
        } else {
            resolvedMosaic = mosaic
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.cgContext.draw(base, in: rect)
        for mark in marks {
            AnnotationDrawing.draw(mark, mosaic: resolvedMosaic)
        }
        NSGraphicsContext.restoreGraphicsState()
        let out = rep.cgImage ?? base
        PerfLog.since(started, "editor.composite.bg", "size=\(width)x\(height) marks=\(marks.count)")
        return out
    }

    func renderCGImage() -> CGImage? {
        guard !session.marks.isEmpty else { return cgImage }
        return Self.compositeCGImage(base: cgImage, marks: session.marks, mosaic: mosaicBank)
    }

    func render() -> NSImage {
        guard !session.marks.isEmpty else { return image }
        guard let outCG = renderCGImage() else { return image }
        return Self.makeNSImage(from: outCG)
    }

    func renderAsync(completion: @escaping @MainActor (NSImage) -> Void) {
        let base = cgImage
        let marks = session.marks
        let currentImage = image
        let cachedMosaic = mosaicBank
        guard !marks.isEmpty else {
            completion(currentImage)
            return
        }
        Task {
            let nsImage = await Task.detached(priority: .userInitiated) {
                let outCG = Self.compositeCGImage(base: base, marks: marks, mosaic: cachedMosaic)
                return Self.makeNSImage(from: outCG)
            }.value
            completion(nsImage)
        }
    }

    func copy(completion: ((Bool) -> Void)? = nil) {
        let mainStart = CFAbsoluteTimeGetCurrent()
        renderAsync { [weak self] rendered in
            guard let self else { completion?(false); return }
            self.exporter.copy(rendered) { [weak self] ok in
                if ok, let self {
                    TransientToast.show(self.state.text("已复制到剪贴板", "Copied to the clipboard"))
                }
                PerfLog.since(mainStart, "editor.copy.total", "ok=\(ok)")
                completion?(ok)
            }
        }
        PerfLog.since(mainStart, "editor.copy.main", "marks=\(session.marks.count)")
    }

    func save() {
        renderAsync { [weak self] rendered in
            self?.exporter.save(rendered)
        }
    }

    func confirm(onClose: @escaping () -> Void) {
        let mainStart = CFAbsoluteTimeGetCurrent()
        let edited = hasEdits
        renderAsync { [weak self] rendered in
            guard let self else { onClose(); return }
            if edited {
                self.exporter.copyAndStore(rendered) { [weak self] url in
                    if let self {
                        if let url {
                            TransientToast.show(self.state.text("已复制，并另存到截图历史：\(url.lastPathComponent)", "Copied and saved as new history item: \(url.lastPathComponent)"))
                        } else {
                            TransientToast.show(self.state.text("已复制到剪贴板", "Copied to the clipboard"))
                        }
                    }
                    PerfLog.since(mainStart, "editor.confirm.total", "edited=1 saved=\(url != nil)")
                    onClose()
                }
            } else {
                self.exporter.copy(rendered) { [weak self] ok in
                    if ok, let self {
                        TransientToast.show(self.state.text("已复制到剪贴板", "Copied to the clipboard"))
                    }
                    PerfLog.since(mainStart, "editor.confirm.total", "edited=0 ok=\(ok)")
                    onClose()
                }
            }
        }
        PerfLog.since(mainStart, "editor.confirm.main", "marks=\(session.marks.count) edited=\(edited)")
    }

    func share(from view: NSView?) {
        renderAsync { [weak self] rendered in
            self?.exporter.share(rendered, from: view)
        }
    }
}

struct AnnotationEditor: View {
    @ObservedObject var model: AnnotationModel
    @ObservedObject private var session: CaptureOverlaySession
    var onPin: (NSImage) -> Void
    var onOCR: (NSImage) -> Void
    var onTranslate: (NSImage) -> Void
    var onClose: () -> Void

    init(model: AnnotationModel,
         onPin: @escaping (NSImage) -> Void,
         onOCR: @escaping (NSImage) -> Void,
         onTranslate: @escaping (NSImage) -> Void = { _ in },
         onClose: @escaping () -> Void = {}) {
        self.model = model
        self.session = model.session
        self.onPin = onPin
        self.onOCR = onOCR
        self.onTranslate = onTranslate
        self.onClose = onClose
    }

    var body: some View {
        VStack(spacing: 0) {
            EditorWindowToolbar(
                model: model,
                session: session,
                onAction: handleAction
            )

            Divider()

            EditorInspectorBar(model: model, session: session)

            Divider()

            AnnotationCanvas(model: model, session: session, onConfirm: { handleAction(.confirm) }, onCancel: handleCancel)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .underPageBackgroundColor))

            Divider()

            HStack(spacing: 12) {
                HStack(spacing: 6) {
                    Image(systemName: "viewfinder.rectangular")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text("\(Int(model.pixelSize.width)) × \(Int(model.pixelSize.height)) px")
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("capture.editor.dimensions")
                }

                if !session.marks.isEmpty {
                    Text("·")
                        .foregroundStyle(.quaternary)
                    Text(model.state.text("\(session.marks.count) 处标注", "\(session.marks.count) annotations"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                if model.sourceURL != nil {
                    Text("·")
                        .foregroundStyle(.quaternary)
                    Label(
                        model.state.text("原文件受保护（另存为/完成均不覆盖原图）", "Original file preserved"),
                        systemImage: "lock.shield"
                    )
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }

                Spacer(minLength: 8)

                Picker(model.state.text("缩放", "Zoom"), selection: $model.zoomMode) {
                    Text(model.state.text("适应窗口", "Fit Window")).tag(EditorZoomMode.fitWindow)
                    Text(model.state.text("适应宽度", "Fit Width")).tag(EditorZoomMode.fitWidth)
                    Text("100%").tag(EditorZoomMode.actualSize)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 196)
                .accessibilityIdentifier("capture.editor.zoom")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(.bar)
        }
    }

    private func handleAction(_ action: CaptureOverlayAction) {
        switch action {
        case .ocr:
            model.renderAsync { onOCR($0) }
        case .translate:
            model.renderAsync { onTranslate($0) }
        case .pin:
            model.renderAsync { onPin($0) }
        case .copy:
            model.copy()
        case .save:
            model.save()
        case .confirm:
            model.confirm(onClose: onClose)
        case .longCapture:
            break
        }
    }

    private func handleCancel() {
        if session.selectedMarkID != nil {
            session.clearSelection()
        } else if session.tool != .select {
            session.chooseTool(.select)
        } else {
            onClose()
        }
    }
}

/// Compact native window toolbar for standalone history/imported image editing.
/// Reuses `CaptureOverlaySession` and `CaptureToolButton(compact: true)` without
/// embedding the floating overlay HUD pill into the window.
private struct EditorWindowToolbar: View {
    @ObservedObject var model: AnnotationModel
    @ObservedObject var session: CaptureOverlaySession
    let onAction: (CaptureOverlayAction) -> Void

    var body: some View {
        HStack(spacing: 8) {
            // Left: Annotation tools + Undo/Redo in a compact native control group
            HStack(spacing: 1) {
                ForEach(AnnotationTool.editorTools) { tool in
                    CaptureToolButton(
                        symbol: tool.symbol,
                        text: tool == .text ? "A" : nil,
                        active: session.displayedTool == tool,
                        enabled: true,
                        title: tool.localizedTitle(in: session.state),
                        identifier: "capture.tool.\(tool.rawValue)",
                        compact: true
                    ) {
                        session.chooseTool(tool)
                    }
                }

                toolbarSeparator

                CaptureToolButton(
                    symbol: "arrow.uturn.backward",
                    active: false,
                    enabled: session.canUndo,
                    title: session.state.text("撤销", "Undo"),
                    shortcut: "⌘Z",
                    identifier: "capture.action.undo",
                    compact: true
                ) {
                    session.undo()
                }
                CaptureToolButton(
                    symbol: "arrow.uturn.forward",
                    active: false,
                    enabled: session.canRedo,
                    title: session.state.text("重做", "Redo"),
                    shortcut: "⇧⌘Z",
                    identifier: "capture.action.redo",
                    compact: true
                ) {
                    session.redo()
                }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 3)
            .background(Color.primary.opacity(0.045), in: .rect(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.primary.opacity(0.08), lineWidth: 1))
            .fixedSize(horizontal: true, vertical: false)

            Spacer(minLength: 6)

            // Center-right: OCR / Translate / Pin / Share utility actions
            HStack(spacing: 2) {
                EditorUtilityButton(
                    title: session.state.text("识字", "OCR"),
                    symbol: "text.viewfinder",
                    identifier: "capture.action.ocr"
                ) {
                    onAction(.ocr)
                }
                EditorUtilityButton(
                    title: session.state.text("翻译", "Translate"),
                    symbol: "character.bubble",
                    identifier: "capture.action.translate"
                ) {
                    onAction(.translate)
                }
                EditorUtilityButton(
                    title: session.state.text("贴图", "Pin"),
                    symbol: "pin",
                    identifier: "capture.action.pin"
                ) {
                    onAction(.pin)
                }
                EditorUtilityButton(
                    title: session.state.text("分享", "Share"),
                    symbol: "square.and.arrow.up",
                    identifier: "capture.action.share"
                ) {
                    model.share(from: NSApp.keyWindow?.contentView)
                }
            }
            .fixedSize(horizontal: true, vertical: false)

            toolbarSeparator

            // Right: Export & Finish actions in native macOS window button style
            HStack(spacing: 6) {
                Button {
                    onAction(.copy)
                } label: {
                    Label(session.state.text("复制", "Copy"), systemImage: "doc.on.clipboard")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(session.state.text("复制到剪贴板 (⌘C)", "Copy to clipboard (⌘C)"))
                .accessibilityIdentifier("capture.action.copy")

                Button {
                    onAction(.save)
                } label: {
                    Label(session.state.text("另存为…", "Save As…"), systemImage: "square.and.arrow.down")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(session.state.text("另存为新文件，不覆盖原图 (⌘S)", "Save as a new file without overwriting original (⌘S)"))
                .accessibilityIdentifier("capture.action.save")

                Button {
                    onAction(.confirm)
                } label: {
                    Label(session.state.text("完成", "Done"), systemImage: "checkmark")
                        .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(nsColor: AnnotationPalette.accent))
                .controlSize(.small)
                .help(session.state.text("复制并保存为新历史记录 (回车)", "Copy and save as new history item (Return)"))
                .accessibilityIdentifier("capture.action.confirm")
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity)
        .background(.bar)
        .onAppear {
            PerfLog.mark("capture.toolbar.appear", "buttons=\(AnnotationTool.editorTools.count)")
        }
    }

    private var toolbarSeparator: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.12))
            .frame(width: 1, height: 18)
            .padding(.horizontal, 3)
    }
}

private struct EditorUtilityButton: View {
    let title: String
    let symbol: String
    let identifier: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .medium))
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
            }
            .padding(.horizontal, 7)
            .frame(height: 26)
            .fixedSize(horizontal: true, vertical: false)
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.primary)
        .background(hovered ? Color.primary.opacity(0.07) : Color.clear, in: .rect(cornerRadius: 6))
        .onHover { hovered = $0 }
        .accessibilityIdentifier(identifier)
    }
}

/// Fixed-height native sub-toolbar that hosts `CapturePropertyContent` when an
/// annotation tool or mark is active, or contextual hints when in pointer/crop
/// mode, preventing vertical canvas reflow when switching tools.
private struct EditorInspectorBar: View {
    @ObservedObject var model: AnnotationModel
    @ObservedObject var session: CaptureOverlaySession

    var body: some View {
        HStack(spacing: 10) {
            if session.propertyTool != nil {
                ScrollView(.horizontal, showsIndicators: false) {
                    CapturePropertyContent(session: session)
                }
                Spacer(minLength: 8)
                if session.selectedMarkID != nil {
                    Button(role: .destructive) {
                        session.deleteSelected()
                    } label: {
                        Label(session.state.text("删除标注", "Delete"), systemImage: "trash")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.red)
                    .help(session.state.text("删除选中标注 (Delete)", "Delete selected annotation (Delete)"))
                    .accessibilityIdentifier("capture.action.deleteSelected")
                }
            } else if session.displayedTool == .crop {
                Image(systemName: "crop")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color(nsColor: AnnotationPalette.accent))
                Text(session.state.text(
                    "在画面上拖动框选需要保留的区域，松开鼠标即可裁剪 · ⌘Z 可随时撤销恢复原图尺寸",
                    "Drag across the image to crop · Press ⌘Z at any time to restore full resolution"
                ))
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                Spacer(minLength: 8)
            } else {
                Image(systemName: "cursorarrow.click")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(session.state.text(
                    "点击标注对象选择并拖动 · 双击文字/标签重新编辑 · Delete 删除选中项 · ⌘Z 撤销",
                    "Click an annotation to select and move · Double-click text/label to edit · Delete removes · ⌘Z undo"
                ))
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                Spacer(minLength: 8)
            }
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity)
        .frame(height: 36)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

struct AnnotationCanvas: NSViewRepresentable {
    @ObservedObject var model: AnnotationModel
    @ObservedObject var session: CaptureOverlaySession
    var onConfirm: () -> Void
    var onCancel: () -> Void

    func makeNSView(context: Context) -> EditorScrollContainerView {
        EditorScrollContainerView(model: model, onConfirm: onConfirm, onCancel: onCancel)
    }

    func updateNSView(_ nsView: EditorScrollContainerView, context: Context) {
        nsView.onConfirm = onConfirm
        nsView.onCancel = onCancel
        nsView.updateLayoutAndRedraw()
    }
}

final class EditorScrollContainerView: NSView {
    let scrollView = NSScrollView()
    let canvasView: EditorCanvasView
    private var lastZoomMode: EditorZoomMode?
    private var lastPixelSize: CGSize = .zero

    var onConfirm: () -> Void {
        get { canvasView.onConfirm }
        set { canvasView.onConfirm = newValue }
    }
    var onCancel: () -> Void {
        get { canvasView.onCancel }
        set { canvasView.onCancel = newValue }
    }

    init(model: AnnotationModel, onConfirm: @escaping () -> Void, onCancel: @escaping () -> Void) {
        self.canvasView = EditorCanvasView(model: model, onConfirm: onConfirm, onCancel: onCancel)
        super.init(frame: .zero)
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .underPageBackgroundColor
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.documentView = canvasView
        scrollView.autoresizingMask = [.width, .height]
        addSubview(scrollView)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layout() {
        super.layout()
        scrollView.frame = bounds
        updateCanvasFrame(scrollToTopIfNeeded: false)
    }

    func updateLayoutAndRedraw() {
        let modeChanged = lastZoomMode != canvasView.model.zoomMode
        let sizeChanged = lastPixelSize != canvasView.model.pixelSize
        updateCanvasFrame(scrollToTopIfNeeded: modeChanged || sizeChanged)
        canvasView.needsDisplay = true
    }

    private func updateCanvasFrame(scrollToTopIfNeeded: Bool) {
        let viewport = scrollView.contentSize
        guard viewport.width > 16, viewport.height > 16 else { return }
        let px = canvasView.model.pixelSize
        guard px.width > 0, px.height > 0 else { return }
        let needsTopScroll = scrollToTopIfNeeded || lastZoomMode != canvasView.model.zoomMode || lastPixelSize != px
        lastZoomMode = canvasView.model.zoomMode
        lastPixelSize = px
        let margin: CGFloat = 28
        let targetFrame: CGRect
        switch canvasView.model.zoomMode {
        case .fitWindow:
            targetFrame = CGRect(origin: .zero, size: viewport)
        case .fitWidth:
            let availableWidth = max(64, viewport.width - margin * 2)
            let scale = min(1.0, availableWidth / px.width)
            let drawHeight = ceil(px.height * scale + margin * 2)
            let drawWidth = max(viewport.width, ceil(px.width * scale + margin * 2))
            targetFrame = CGRect(x: 0, y: 0, width: drawWidth, height: max(viewport.height, drawHeight))
        case .actualSize:
            let backingScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            let pointWidth = px.width / max(1, backingScale)
            let pointHeight = px.height / max(1, backingScale)
            let drawWidth = max(viewport.width, ceil(pointWidth + margin * 2))
            let drawHeight = max(viewport.height, ceil(pointHeight + margin * 2))
            targetFrame = CGRect(x: 0, y: 0, width: drawWidth, height: drawHeight)
        }
        if canvasView.frame.size != targetFrame.size {
            canvasView.frame = targetFrame
        }
        if needsTopScroll, canvasView.model.zoomMode != .fitWindow {
            let topPoint = NSPoint(x: 0, y: max(0, canvasView.bounds.height - viewport.height))
            scrollView.contentView.scroll(to: topPoint)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }
}

final class EditorCanvasView: NSView {
    let model: AnnotationModel
    var session: CaptureOverlaySession { model.session }
    var onConfirm: () -> Void
    var onCancel: () -> Void
    private var originalMark: Mark?
    private var dragStart = CGPoint.zero
    private var markHandle: OverlayHandle?
    private var editRecorded = false
    private var gestureMoved = false
    private var textEditor: InlineTextEditor?
    private var editingMarkID: UUID?
    private var editingStart = CGPoint.zero
    override var acceptsFirstResponder: Bool { true }

    init(model: AnnotationModel, onConfirm: @escaping () -> Void, onCancel: @escaping () -> Void) {
        self.model = model
        self.onConfirm = onConfirm
        self.onCancel = onCancel
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var imageRect: CGRect {
        let size = model.pixelSize
        guard size.width > 0, size.height > 0, bounds.width > 8, bounds.height > 8 else { return .zero }
        let margin: CGFloat = 24
        let scale: CGFloat
        switch model.zoomMode {
        case .fitWindow:
            scale = max(0.01, min((bounds.width - margin * 2) / size.width, (bounds.height - margin * 2) / size.height))
        case .fitWidth:
            scale = max(0.01, min(1.0, (bounds.width - margin * 2) / size.width))
        case .actualSize:
            let backing = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            scale = 1.0 / max(1.0, backing)
        }
        let fit = CGSize(width: size.width * scale, height: size.height * scale)
        return CGRect(x: bounds.midX - fit.width / 2, y: bounds.midY - fit.height / 2, width: fit.width, height: fit.height)
    }

    private var imageScale: CGFloat {
        model.pixelSize.width > 0 ? imageRect.width / model.pixelSize.width : 1
    }

    private func pixel(_ event: NSEvent) -> CGPoint {
        let p = convert(event.locationInWindow, from: nil)
        let r = imageRect
        let size = model.pixelSize
        return CGPoint(
            x: max(0, min(size.width, (p.x - r.minX) / max(0.001, r.width) * size.width)),
            y: max(0, min(size.height, (p.y - r.minY) / max(0.001, r.height) * size.height))
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.underPageBackgroundColor.setFill()
        NSBezierPath(rect: dirtyRect).fill()
        let r = imageRect
        guard r.width > 1, r.height > 1, let ctx = NSGraphicsContext.current?.cgContext else { return }

        ctx.saveGState()
        ctx.interpolationQuality = .high
        ctx.draw(model.cgImage, in: r)
        ctx.setStrokeColor(NSColor.separatorColor.withAlphaComponent(0.45).cgColor)
        ctx.setLineWidth(1)
        ctx.stroke(r.insetBy(dx: -0.5, dy: -0.5))
        ctx.restoreGState()

        NSGraphicsContext.saveGraphicsState()
        let transform = AffineTransform(translationByX: r.minX, byY: r.minY)
        (transform as NSAffineTransform).concat()
        let scale = NSAffineTransform()
        scale.scale(by: imageScale)
        scale.concat()

        let mosaic = model.mosaicBank
        for mark in session.marks where mark.id != editingMarkID {
            AnnotationDrawing.draw(mark, mosaic: mosaic)
        }
        if let draft = session.draft {
            AnnotationDrawing.draw(draft, mosaic: mosaic)
        }
        if let id = session.selectedMarkID, let selected = session.marks.first(where: { $0.id == id }) {
            AnnotationDrawing.drawSelection(selected)
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let local = convert(event.locationInWindow, from: nil)
        guard imageRect.contains(local) else {
            if textEditor != nil { finishText() }
            session.selectedMarkID = nil
            needsDisplay = true
            return
        }
        let p = pixel(event)
        if textEditor != nil { return }
        gestureMoved = false

        if event.clickCount >= 2 {
            session.draft = nil
            if let hit = mark(at: p) {
                if hit.tool == .text || hit.tool == .tag { beginEditing(hit) }
                else { session.select(hit) }
                return
            }
            onConfirm()
            return
        }

        let handleTolerance = max(8, 8 / max(0.15, imageScale))
        if !event.modifierFlags.contains(.option), let hit = mark(at: p) {
            session.select(hit)
            originalMark = hit
            if let handle = OverlayGeometry.handle(at: p, in: hit.bounds.insetBy(dx: -4, dy: -4), tolerance: handleTolerance) {
                markHandle = handle
                session.phase = .resizingMark
            } else {
                markHandle = nil
                session.phase = .movingMark
            }
            dragStart = p
            editRecorded = false
            needsDisplay = true
            return
        }

        switch session.tool {
        case .select:
            session.selectedMarkID = nil
            originalMark = nil
            markHandle = nil
        case .text:
            session.selectedMarkID = nil
            beginNewText(at: p)
        case .tag:
            session.selectedMarkID = nil
            var tag = session.makeMark(tool: .tag, start: p, end: p)
            tag.tagNumber = session.nextTagNumber
            session.commit(tag)
            session.select(tag)
        default:
            session.selectedMarkID = nil
            let points = (session.usesBrushStroke(for: session.tool) || session.tool != .mosaic) ? [p] : []
            session.draft = session.makeMark(tool: session.tool, start: p, end: p, points: points)
            session.phase = .drawing
        }
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let p = pixel(event)
        if hypot(p.x - dragStart.x, p.y - dragStart.y) > 1 { gestureMoved = true }
        if let originalMark {
            if !editRecorded, hypot(p.x - dragStart.x, p.y - dragStart.y) > 1 {
                model.checkpoint()
                editRecorded = true
            }
            var mark = originalMark
            if let markHandle {
                let target = OverlayGeometry.resize(originalMark.bounds, handle: markHandle, to: p, within: CGRect(origin: .zero, size: model.pixelSize), minimum: 4)
                mark.scale(from: originalMark.bounds, to: target)
            } else {
                mark.move(by: CGSize(width: p.x - dragStart.x, height: p.y - dragStart.y))
            }
            session.replace(mark, recordingHistory: false)
        } else if var draft = session.draft {
            draft.end = p
            if draft.tool == .pen || (draft.tool == .mosaic && draft.mosaicStyle == .brush) { draft.points.append(p) }
            session.draft = draft
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        if var mark = session.draft {
            mark.end = pixel(event)
            if mark.tool == .crop {
                if mark.rect.width > 4, mark.rect.height > 4 {
                    model.applyCrop(mark.rect)
                }
            } else if mark.tool == .mosaic, mark.mosaicStyle == .region {
                mark.points = []
                if mark.rect.width > 2, mark.rect.height > 2 {
                    session.commit(mark)
                    session.select(mark)
                } else if !gestureMoved {
                    session.clearSelection()
                }
            } else {
                let moved = abs(mark.end.x - mark.start.x) > 2 || abs(mark.end.y - mark.start.y) > 2 || mark.points.count > 2
                let isStroke = mark.tool == .pen
                if moved && (isStroke || mark.tool == .arrow || mark.bounds.width > 2 || mark.bounds.height > 2) {
                    session.commit(mark)
                    session.select(mark)
                } else if !gestureMoved {
                    session.clearSelection()
                }
            }
            session.draft = nil
        }
        originalMark = nil
        markHandle = nil
        editRecorded = false
        session.phase = .idle
        needsDisplay = true
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onCancel()
            needsDisplay = true
            return
        }
        if event.keyCode == 36 || event.keyCode == 76 {
            onConfirm()
            return
        }
        if event.modifierFlags.contains(.command), let character = event.charactersIgnoringModifiers?.lowercased() {
            switch character {
            case "z":
                event.modifierFlags.contains(.shift) ? session.redo() : session.undo()
                needsDisplay = true
                return
            case "c":
                model.copy()
                return
            case "s":
                model.save()
                return
            case "a":
                session.selectedMarkID = session.marks.last?.id
                needsDisplay = true
                return
            default:
                break
            }
        }
        if event.keyCode == 51 || event.keyCode == 117 {
            session.deleteSelected()
            needsDisplay = true
            return
        }
        if event.keyCode == 48 {
            let tools = AnnotationTool.editorTools
            let current = tools.firstIndex(of: session.displayedTool)
            let next = event.modifierFlags.contains(.shift)
                ? ((current ?? 0) + tools.count - 1) % tools.count
                : ((current ?? -1) + 1) % tools.count
            session.chooseTool(tools[next])
            needsDisplay = true
            return
        }
        if let selected = session.selectedMark, [123, 124, 125, 126].contains(event.keyCode) {
            let step: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
            var mark = selected
            let dx: CGFloat = event.keyCode == 123 ? -step : event.keyCode == 124 ? step : 0
            let dy: CGFloat = event.keyCode == 125 ? -step : event.keyCode == 126 ? step : 0
            model.checkpoint()
            mark.move(by: CGSize(width: dx, height: dy))
            session.replace(mark, recordingHistory: false)
            needsDisplay = true
        }
    }

    private func mark(at p: CGPoint) -> Mark? {
        session.marks.reversed().first { $0.contains(p) }
    }

    private func beginNewText(at p: CGPoint) {
        editingStart = p
        editingMarkID = nil
        let size = CGSize(width: 260, height: 64)
        presentTextEditor(pixelRect: CGRect(origin: CGPoint(x: p.x, y: max(0, p.y - size.height)), size: size), text: session.text, markID: nil)
    }

    private func beginEditing(_ mark: Mark) {
        session.select(mark)
        editingStart = mark.start
        editingMarkID = mark.id
        let size = CGSize(width: max(160, min(360, mark.textSize.width + 24)), height: max(56, min(200, mark.textSize.height + 16)))
        presentTextEditor(pixelRect: CGRect(x: mark.start.x, y: max(0, mark.start.y - size.height), width: size.width, height: size.height),
                          text: mark.text, markID: mark.id)
    }

    private func presentTextEditor(pixelRect: CGRect, text: String, markID: UUID?) {
        let frame = CGRect(
            x: imageRect.minX + pixelRect.minX * imageScale,
            y: imageRect.minY + pixelRect.minY * imageScale,
            width: max(140, pixelRect.width * imageScale),
            height: max(48, pixelRect.height * imageScale)
        )
        let editor = InlineTextEditor(frame: frame)
        editor.string = text
        editor.font = AnnotationFonts.font(session.fontName, size: max(12, session.fontSize * imageScale))
        editor.textColor = NSColor(session.color)
        editor.backgroundColor = NSColor.black.withAlphaComponent(0.62)
        editor.drawsBackground = true
        editor.isRichText = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.textContainerInset = NSSize(width: 6, height: 5)
        editor.onCommit = { [weak self] value in self?.commitText(value, markID: markID) }
        editor.onCancel = { [weak self] in self?.finishText() }
        addSubview(editor)
        textEditor = editor
        session.editingMarkID = markID
        session.phase = .editing
        window?.makeFirstResponder(editor)
    }

    private func commitText(_ value: String, markID: UUID?) {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        session.text = text
        if let markID, var mark = session.marks.first(where: { $0.id == markID }) {
            if mark.text != text {
                model.checkpoint()
                mark.text = text
                session.replace(mark, recordingHistory: false)
            }
        } else if !text.isEmpty {
            var mark = session.makeMark(tool: .text, start: editingStart, end: editingStart)
            mark.text = text
            session.commit(mark)
            session.select(mark)
        }
        finishText()
    }

    private func finishText() {
        textEditor?.removeFromSuperview()
        textEditor = nil
        editingMarkID = nil
        session.editingMarkID = nil
        session.phase = .idle
        needsDisplay = true
    }
}
