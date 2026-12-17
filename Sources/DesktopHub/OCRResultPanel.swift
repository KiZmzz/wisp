import AppKit
import SwiftUI
import Vision
import Translation
import NaturalLanguage

enum OCRResultMode: Sendable, Equatable { case recognize, translate }

enum OCRRecognitionState: Equatable {
    case recognizing
    case success
    case empty
    case failed(String)
}

enum OCRTranslationState: Equatable {
    case idle
    case preparing
    case translating
    case success
    case unsupported(String)
    case failed(String)
}

enum OCRTranslationTarget: String, CaseIterable, Identifiable {
    case simplifiedChinese = "zh-Hans"
    case english = "en"
    case japanese = "ja"
    case korean = "ko"
    case french = "fr"
    case german = "de"

    var id: String { rawValue }
    var locale: Locale.Language { Locale.Language(identifier: rawValue) }
    func title(english: Bool) -> String {
        switch self {
        case .simplifiedChinese: return english ? "Simplified Chinese" : "简体中文"
        case .english: return english ? "English" : "英语"
        case .japanese: return english ? "Japanese" : "日语"
        case .korean: return english ? "Korean" : "韩语"
        case .french: return english ? "French" : "法语"
        case .german: return english ? "German" : "德语"
        }
    }
}

enum OCRCopyTarget: Equatable { case original, translation }

private enum OCRVisionResult: Sendable {
    case text(String)
    case failure(String)
}

@MainActor
final class OCRResultModel: ObservableObject {
    let id = UUID()
    let image: NSImage
    let mode: OCRResultMode
    let qr: Bool
    let state: HubState
    let pixelSize: CGSize
    let actualSize: NSSize

    @Published var recognition: OCRRecognitionState = .recognizing
    @Published var text = ""
    @Published var translationState: OCRTranslationState = .idle
    @Published var translation = ""
    @Published var target: OCRTranslationTarget = .simplifiedChinese
    @Published var sourceLabel: String?
    @Published var copyFeedback: OCRCopyTarget?
    @Published var downloadHint = false
    @Published var configuration: TranslationSession.Configuration?
    /// Changing this identity recreates the hidden translation host so a retry
    /// after a failed session reliably starts a fresh TranslationSession.
    @Published var translationRunID = UUID()

    /// Acceptance-only fault boundary. Real offline conditions are owned by
    /// macOS's translation service; this lets the UI's error/retry path run
    /// without changing the machine's network.
    static var acceptanceFailure: Error?

    private var ocrTask: Task<Void, Never>?
    private var translationTimeoutTask: Task<Void, Never>?
    private var availabilityTask: Task<Void, Never>?
    private var copyResetTask: Task<Void, Never>?
    private var ocrGeneration = 0
    private var translationGeneration = 0
    private var autoTarget = true
    private var pendingAutoTranslate = false
    private var sourceTextAtTranslation = ""
    private var translationSource: Locale.Language?

    init(image: NSImage, mode: OCRResultMode, qr: Bool, state: HubState) {
        self.image = image
        self.mode = mode
        self.qr = qr
        self.state = state
        if let preferred = OCRTranslationTarget(rawValue: state.preferences.captureTranslationTarget) {
            target = preferred
            autoTarget = false
        }
        let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        pixelSize = CGSize(width: cg?.width ?? Int(image.size.width), height: cg?.height ?? Int(image.size.height))
        actualSize = image.size.width > 1 ? image.size : NSSize(width: max(1, pixelSize.width), height: max(1, pixelSize.height))
    }

    var title: String {
        if qr { return state.text("二维码", "QR code") }
        return mode == .translate ? state.text("翻译", "Translate") : state.text("识字", "Recognize text")
    }

    var showsTranslation: Bool { mode == .translate || translationState != .idle }

    var recognitionSummary: String? {
        switch recognition {
        case .recognizing: return state.text("正在识别…", "Recognizing…")
        case .success: return state.text("识别完成 · \(text.count) 字符", "Recognized · \(text.count) characters")
        case .empty: return state.text("未识别到文字", "No text found")
        case .failed: return state.text("识别失败", "Recognition failed")
        }
    }

    func start() {
        pendingAutoTranslate = mode == .translate
        runOCR()
    }

    func runOCR() {
        ocrTask?.cancel()
        translationTimeoutTask?.cancel(); translationTimeoutTask = nil
        ocrGeneration += 1
        let generation = ocrGeneration
        recognition = .recognizing
        text = ""
        translation = ""
        translationState = .idle
        sourceLabel = nil
        downloadHint = false
        configuration = nil
        translationGeneration += 1
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            recognition = .failed(state.text("无法读取选区图像。", "The selected image could not be read."))
            return
        }
        let qr = self.qr
        let started = CFAbsoluteTimeGetCurrent()
        ocrTask = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Self.recognize(cg, qr: qr)
            }.value
            guard !Task.isCancelled, let self, self.ocrGeneration == generation else { return }
            switch result {
            case .failure(let message):
                self.recognition = .failed(message)
                PerfLog.mark("ocr.fail", "chars=0 error=\(message)")
            case .text(let value):
                PerfLog.since(started, "ocr.finish", "chars=\(value.count) qr=\(qr)")
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    self.recognition = .empty
                    return
                }
                self.text = value
                self.recognition = .success
                self.sourceLabel = Self.detectedLanguage(value, english: self.state.english)
                if self.autoTarget { self.target = Self.preferredTarget(for: value) }
                self.refreshDownloadHint()
                if self.pendingAutoTranslate {
                    self.pendingAutoTranslate = false
                    self.requestTranslation()
                }
            }
        }
    }

    func updateText(_ next: String) {
        guard next != text else { return }
        text = next
        translationTimeoutTask?.cancel(); translationTimeoutTask = nil
        translationGeneration += 1
        configuration = nil
        translation = ""
        translationState = .idle
        downloadHint = false
        sourceLabel = Self.detectedLanguage(next, english: state.english)
        if autoTarget, !next.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            target = Self.preferredTarget(for: next)
        }
        refreshDownloadHint()
    }

    func updateTranslation(_ next: String) {
        translation = next
    }

    func selectTarget(_ next: OCRTranslationTarget) {
        autoTarget = false
        let shouldRetranslate = (mode == .translate || translationState != .idle) && recognition == .success
        target = next
        refreshDownloadHint()
        if shouldRetranslate { requestTranslation() }
    }

    /// Marks a supported-but-not-installed target before the user starts a
    /// translation, so the download dependency is visible up front.
    private func refreshDownloadHint() {
        availabilityTask?.cancel()
        guard recognition == .success else { return }
        let sourceText = text
        guard let source = Self.dominantLocale(sourceText) else { return }
        let wanted = target
        availabilityTask = Task { [weak self] in
            let status = await LanguageAvailability().status(from: source, to: wanted.locale)
            guard !Task.isCancelled, let self, self.target == wanted else { return }
            switch status {
            case .supported:
                self.downloadHint = true
            case .installed:
                self.downloadHint = false
            case .unsupported:
                self.downloadHint = false
            @unknown default:
                break
            }
            PerfLog.mark("translation.target.status", "target=\(wanted.rawValue) status=\(String(describing: status)) hint=\(self.downloadHint)")
        }
    }

    func requestTranslation() {
        guard recognition == .success else { return }
        let source = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !source.isEmpty else { return }
        translationGeneration += 1
        let generation = translationGeneration
        translationTimeoutTask?.cancel()
        guard let detected = Self.dominantLocale(source) else {
            translationState = .failed(state.text("无法自动识别源语言。请编辑原文后重试。",
                                                  "The source language could not be identified automatically. Edit the text and retry."))
            return
        }
        translationSource = detected
        sourceTextAtTranslation = text
        translation = ""
        translationState = .preparing
        downloadHint = false
        TooltipController.shared.hide()
        configuration = nil
        var next = TranslationSession.Configuration(source: detected, target: target.locale)
        next.invalidate()
        configuration = next
        translationRunID = UUID()
        PerfLog.mark("translation.request", "source=\(detected.maximalIdentifier) target=\(target.rawValue) chars=\(source.count)")
        translationTimeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(180))
            guard !Task.isCancelled, let self, self.translationGeneration == generation else { return }
            guard self.translationState == .preparing || self.translationState == .translating else { return }
            self.translationState = .failed(self.state.text(
                "翻译准备超时。若系统下载窗口仍在，请完成下载后重试；否则请检查网络或系统翻译设置。",
                "Translation setup timed out. If the system download window is still open, finish it and retry; otherwise check the network or system translation settings."))
            self.configuration = nil
            PerfLog.mark("translation.fail", "code=timeout target=\(self.target.rawValue)")
        }
    }

    func performTranslation(_ session: TranslationSession) async {
        let generation = translationGeneration
        let source = sourceTextAtTranslation.isEmpty ? text : sourceTextAtTranslation
        guard !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        // Only the recognized text goes to the system translator. The image is
        // never handed to the translation framework.
        let availability = LanguageAvailability()
        let detectedSource = translationSource
        let status: LanguageAvailability.Status?
        if let detectedSource {
            status = await availability.status(from: detectedSource, to: target.locale)
        } else {
            status = try? await availability.status(for: source, to: target.locale)
        }
        if let status {
            guard generation == translationGeneration else { return }
            PerfLog.mark("translation.availability", "status=\(String(describing: status)) source=\(detectedSource?.maximalIdentifier ?? "auto") target=\(target.rawValue)")
            switch status {
            case .unsupported:
                translationState = .unsupported(state.text("系统翻译不支持这组语言。请更换目标语言。",
                                                           "macOS translation does not support this language pair. Choose another target."))
                return
            case .supported:
                downloadHint = true
                PerfLog.mark("translation.download.required", "source=\(detectedSource?.maximalIdentifier ?? "auto") target=\(target.rawValue)")
            case .installed:
                downloadHint = false
            @unknown default:
                break
            }
        }
        do {
            if let injected = Self.acceptanceFailure {
                Self.acceptanceFailure = nil
                throw injected
            }
            translationState = .preparing
            PerfLog.mark("translation.prepare.start", "source=\(detectedSource?.maximalIdentifier ?? "auto") target=\(target.rawValue) download=\(downloadHint)")
            try await session.prepareTranslation()
            guard generation == translationGeneration else { return }
            translationState = .translating
            let response = try await session.translate(source)
            guard generation == translationGeneration else { return }
            translation = response.targetText
            sourceLabel = Self.languageName(response.sourceLanguage.maximalIdentifier, english: state.english)
            translationState = .success
            downloadHint = false
            translationTimeoutTask?.cancel(); translationTimeoutTask = nil
            PerfLog.mark("translation.finish", "source=\(response.sourceLanguage.maximalIdentifier) target=\(response.targetLanguage.maximalIdentifier) chars=\(response.targetText.count)")
        } catch {
            translationTimeoutTask?.cancel(); translationTimeoutTask = nil
            guard generation == translationGeneration else { return }
            handleTranslation(error)
        }
    }

    private func handleTranslation(_ error: Error) {
        if let url = error as? URLError,
           [.notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost, .timedOut].contains(url.code) {
            translationState = .failed(state.text(
                "无法连接网络。系统翻译和语言包下载需要网络；请检查网络后重试。",
                "The network is unavailable. System translation and language-pack downloads need a connection; check the network and retry."))
            PerfLog.mark("translation.fail", "code=offline error=\(url.code.rawValue) target=\(target.rawValue)")
            return
        }
        if TranslationError.alreadyCancelled ~= error {
            translationState = .idle
            return
        }
        if TranslationError.notInstalled ~= error {
            translationState = .failed(state.text(
                "系统翻译语言包未安装。请在“系统设置 > 通用 > 语言与地区 > 翻译语言”中安装所需语言，然后重试。",
                "The system translation language pack is not installed. Install it in System Settings > General > Language & Region > Translation Languages, then retry."))
            PerfLog.mark("translation.fail", "code=not-installed")
            return
        }
        if TranslationError.unsupportedLanguagePairing ~= error ||
            TranslationError.unsupportedSourceLanguage ~= error ||
            TranslationError.unsupportedTargetLanguage ~= error ||
            TranslationError.unableToIdentifyLanguage ~= error {
            translationState = .unsupported(state.text("系统翻译不支持这组语言，或无法判断源语言。",
                                                       "macOS translation does not support this pair or could not identify the source language."))
            PerfLog.mark("translation.fail", "code=unsupported source=\(translationSource?.maximalIdentifier ?? "auto") target=\(target.rawValue) error=\(error)")
            return
        }
        if TranslationError.nothingToTranslate ~= error {
            translationState = .failed(state.text("没有可翻译的文字。", "There is no text to translate."))
            return
        }
        translationState = .failed(state.text("翻译失败：", "Translation failed: ") + error.localizedDescription)
        PerfLog.mark("translation.fail", "error=\(error.localizedDescription)")
    }

    func copyOriginal() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        showCopy(.original)
        PerfLog.mark("ocr.copy", "field=original chars=\(text.count)")
    }

    func copyTranslation() {
        guard !translation.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(translation, forType: .string)
        showCopy(.translation)
        PerfLog.mark("ocr.copy", "field=translation chars=\(translation.count)")
    }

    private func showCopy(_ field: OCRCopyTarget) {
        copyFeedback = field
        copyResetTask?.cancel()
        copyResetTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            if self?.copyFeedback == field { self?.copyFeedback = nil }
        }
    }

    func saveText() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        let base = mode == .translate ? "Translation" : "OCR"
        panel.nameFieldStringValue = "\(base)-\(CaptureService.stamp()).txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        var content = text
        if !translation.isEmpty { content += "\n\n---\n\n" + translation }
        try? content.write(to: url, atomically: true, encoding: .utf8)
        PerfLog.mark("ocr.save", "path=\(url.lastPathComponent) chars=\(content.count)")
    }

    func cancelWork() {
        ocrTask?.cancel(); ocrTask = nil
        copyResetTask?.cancel(); copyResetTask = nil
        translationTimeoutTask?.cancel(); translationTimeoutTask = nil
        availabilityTask?.cancel(); availabilityTask = nil
        Self.acceptanceFailure = nil
        translationGeneration += 1
        configuration = nil
    }

    private nonisolated static func recognize(_ cg: CGImage, qr: Bool) -> OCRVisionResult {
        do {
            let handler = VNImageRequestHandler(cgImage: cg)
            if qr {
                let request = VNDetectBarcodesRequest()
                try handler.perform([request])
                return .text((request.results ?? []).compactMap(\.payloadStringValue).joined(separator: "\n"))
            }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["zh-Hans", "en-US"]
            request.usesLanguageCorrection = true
            try handler.perform([request])
            return .text((request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n"))
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    private nonisolated static func dominantLanguageID(_ text: String) -> String? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        let top = recognizer.languageHypotheses(withMaximum: 1).first
        // Short screenshot lines made almost entirely of labels and product
        // names are often confidently wrong (the fixture rows read as Polish).
        // When the unconstrained guess is weak, bias the detector toward the
        // two languages this product advertises. A strong French/German guess
        // still wins, so the target menu remains useful beyond English/Chinese.
        if let top, top.value >= 0.5 { return top.key.rawValue }
        let biased = NLLanguageRecognizer()
        biased.languageHints = [.english: 1, .simplifiedChinese: 1]
        biased.processString(text)
        return biased.dominantLanguage?.rawValue ?? top?.key.rawValue
    }

    private nonisolated static func dominantCode(_ text: String) -> String? {
        dominantLanguageID(text)?.split(separator: "-").first.map(String.init)
    }

    private nonisolated static func dominantLocale(_ text: String) -> Locale.Language? {
        guard let identifier = dominantLanguageID(text) else { return nil }
        return Locale.Language(identifier: identifier)
    }

    private static func preferredTarget(for text: String) -> OCRTranslationTarget {
        dominantCode(text) == "zh" ? .english : .simplifiedChinese
    }

    private static func detectedLanguage(_ text: String, english: Bool) -> String? {
        guard let code = dominantCode(text) else { return nil }
        return languageName(code, english: english)
    }

    static func languageName(_ identifier: String, english: Bool) -> String {
        let code = identifier.split(separator: "-").first.map(String.init) ?? identifier
        switch code {
        case "zh": return english ? "Chinese" : "中文"
        case "en": return english ? "English" : "英语"
        case "ja": return english ? "Japanese" : "日语"
        case "ko": return english ? "Korean" : "韩语"
        case "fr": return english ? "French" : "法语"
        case "de": return english ? "German" : "德语"
        case "es": return english ? "Spanish" : "西班牙语"
        case "it": return english ? "Italian" : "意大利语"
        case "ru": return english ? "Russian" : "俄语"
        case "pt": return english ? "Portuguese" : "葡萄牙语"
        default: return identifier
        }
    }
}

@MainActor
final class OCRResultPanelController: NSObject, NSWindowDelegate {
    /// Acceptance only: lets the review recorder see the result page.
    static var acceptanceSharingEnabled = false
    private let state: HubState
    private var panels: [NSPanel] = []
    private var models: [ObjectIdentifier: OCRResultModel] = [:]
    private(set) var latestModel: OCRResultModel?
    var visibleTitles: [String] { panels.filter(\.isVisible).map(\.title) }

    init(state: HubState) {
        self.state = state
        super.init()
    }

    func present(image: NSImage, mode: OCRResultMode, qr: Bool = false) {
        TooltipController.shared.hide()
        panels.removeAll { !$0.isVisible }
        let model = OCRResultModel(image: image, mode: mode, qr: qr, state: state)
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let width = min(1040, max(760, visible.width - 120))
        let height = min(660, max(460, visible.height - 140))
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: NSSize(width: width, height: height)),
                            styleMask: [.titled, .closable, .resizable, .miniaturizable, .utilityWindow],
                            backing: .buffered, defer: false)
        panel.title = model.title
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.sharingType = .readOnly
        panel.isReleasedWhenClosed = false
        panel.minSize = NSSize(width: 720, height: 440)
        panel.isMovableByWindowBackground = false
        panel.animationBehavior = .documentWindow
        panel.delegate = self
        panel.contentView = NSHostingView(rootView: OCRResultView(model: model, close: { [weak panel] in panel?.close() }))
        panel.setFrameOrigin(NSPoint(x: visible.midX - width / 2, y: visible.midY - height / 2))
        panel.makeKeyAndOrderFront(nil)
        HubSettingsWindow.activateForOverlay()
        panels.append(panel)
        models[ObjectIdentifier(panel)] = model
        latestModel = model
        model.start()
        PerfLog.mark("ocr.panel.open", "mode=\(mode) qr=\(qr) size=\(Int(width))x\(Int(height)) image=\(Int(model.pixelSize.width))x\(Int(model.pixelSize.height))")
    }

    func windowWillClose(_ notification: Notification) {
        guard let panel = notification.object as? NSPanel else { return }
        let model = models.removeValue(forKey: ObjectIdentifier(panel))
        model?.cancelWork()
        panels.removeAll { $0 === panel }
        if latestModel === model { latestModel = nil }
        TooltipController.shared.hide()
        PerfLog.mark("ocr.panel.close", "remaining=\(panels.count)")
    }

    func closeAll() {
        TooltipController.shared.hide()
        panels.forEach { $0.close() }
        models.values.forEach { $0.cancelWork() }
        models.removeAll()
        panels = []
        latestModel = nil
    }
}

private struct OCRResultView: View {
    @ObservedObject var model: OCRResultModel
    var close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HSplitView {
                OCRImagePane(model: model)
                    .frame(minWidth: 300, idealWidth: 440, maxWidth: .infinity)
                OCRTextPane(model: model)
                    .frame(minWidth: 360, maxWidth: .infinity)
            }
            Divider()
            footer
        }
        .frame(minWidth: 720, minHeight: 440)
        .background(Color(nsColor: .windowBackgroundColor))
        .overlay(alignment: .topLeading) {
            Color.clear
                .frame(width: 1, height: 1)
                .translationTask(model.configuration) { session in
                    await model.performTranslation(session)
                }
                .id(model.translationRunID)
        }
        .onDisappear { model.cancelWork() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: model.qr ? "qrcode.viewfinder" : (model.mode == .translate ? "character.bubble" : "text.viewfinder"))
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(Color(nsColor: AnnotationPalette.accent))
            Text(model.title).font(.system(size: 15, weight: .semibold))
            recognitionBadge
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                Text(model.state.text("目标语言", "Target"))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                TargetLanguagePicker(model: model)
                    .frame(width: 142, height: 24)
                    .hoverTip(model.state.text("选择目标语言", "Choose target language"))
                    .accessibilityIdentifier("ocr.target")
                if model.downloadHint {
                    Label(model.state.text("需下载语言包", "Language pack needed"),
                          systemImage: "arrow.down.circle")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.orange)
                        .hoverTip(model.state.text("目标语言包尚未安装；开始翻译时 macOS 会提示下载。",
                                                   "The target language pack is not installed; macOS will prompt to download it when translation starts."))
                        .accessibilityIdentifier("ocr.downloadHint")
                }
                Button {
                    model.requestTranslation()
                } label: {
                    Label(model.state.text("翻译", "Translate"), systemImage: "character.bubble")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(model.recognition != .success || model.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut("t", modifiers: .command)
                .hoverTip(model.state.text("翻译识别文字", "Translate recognized text"), shortcut: "⌘T")
                .accessibilityIdentifier("ocr.translate")
            }
            Button(action: close) {
                Image(systemName: "xmark").font(.system(size: 12, weight: .semibold))
                    .frame(width: 24, height: 22)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .hoverTip(model.state.text("关闭", "Close"), shortcut: "Esc")
            .accessibilityIdentifier("ocr.close")
        }
        .padding(.horizontal, 14)
        .frame(height: 54)
    }

    private var recognitionBadge: some View {
        Group {
            switch model.recognition {
            case .recognizing:
                HStack(spacing: 5) { ProgressView().controlSize(.mini); Text(model.state.text("识别中…", "Recognizing…")) }
            case .success:
                Label(model.recognitionSummary ?? "", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            case .empty:
                Label(model.recognitionSummary ?? "", systemImage: "text.badge.xmark")
            case .failed:
                Label(model.recognitionSummary ?? "", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(model.recognition == .success ? Color.green : Color.secondary)
        .accessibilityIdentifier("ocr.recognitionState")
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Button {
                model.copyOriginal()
            } label: {
                Label(model.copyFeedback == .original ? model.state.text("已复制", "Copied") : model.state.text("复制原文", "Copy original"),
                      systemImage: model.copyFeedback == .original ? "checkmark" : "doc.on.doc")
            }
            .disabled(model.text.isEmpty)
            .hoverTip(model.state.text("复制原文", "Copy original text"))
            .accessibilityIdentifier("ocr.copyOriginal")

            if model.showsTranslation {
                Button {
                    model.copyTranslation()
                } label: {
                    Label(model.copyFeedback == .translation ? model.state.text("已复制", "Copied") : model.state.text("复制译文", "Copy translation"),
                          systemImage: model.copyFeedback == .translation ? "checkmark" : "character.bubble")
                }
                .disabled(model.translation.isEmpty)
                .hoverTip(model.state.text("复制译文", "Copy translated text"))
                .accessibilityIdentifier("ocr.copyTranslation")
            }
            Spacer()
            Text(model.state.text("翻译由 macOS 在设备端完成，仅发送上方识别文字；截图不会上传。",
                                  "Translation runs on-device with macOS. Only the recognized text is sent; the screenshot is never uploaded."))
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .help(model.state.text("翻译由 macOS 在设备端完成，仅发送上方识别文字；截图不会上传。",
                                       "Translation runs on-device with macOS. Only the recognized text is sent; the screenshot is never uploaded."))
            Button {
                model.saveText()
            } label: { Label(model.state.text("存储文本", "Save text"), systemImage: "square.and.arrow.down") }
                .disabled(model.text.isEmpty)
                .keyboardShortcut("s", modifiers: .command)
                .hoverTip(model.state.text("存储原文与译文", "Save original and translation"), shortcut: "⌘S")
                .accessibilityIdentifier("ocr.save")
            Button(action: close) { Text(model.state.text("关闭", "Close")) }
                .keyboardShortcut(.cancelAction)
                .hoverTip(model.state.text("关闭", "Close"), shortcut: "Esc")
                .accessibilityIdentifier("ocr.closeFooter")
        }
        .padding(.horizontal, 14)
        .frame(height: 46)
    }
}

@MainActor
private struct TargetLanguagePicker: NSViewRepresentable {
    @ObservedObject var model: OCRResultModel

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> NSPopUpButton {
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.bezelStyle = .rounded
        popup.controlSize = .small
        popup.font = .systemFont(ofSize: 11)
        popup.setAccessibilityIdentifier("ocr.target")
        popup.toolTip = model.state.text("选择目标语言", "Choose target language")
        popup.target = context.coordinator
        popup.action = #selector(Coordinator.changed(_:))
        rebuild(popup, coordinator: context.coordinator)
        return popup
    }

    func updateNSView(_ popup: NSPopUpButton, context: Context) {
        context.coordinator.model = model
        context.coordinator.onChange = { model.selectTarget($0) }
        if popup.numberOfItems != OCRTranslationTarget.allCases.count {
            rebuild(popup, coordinator: context.coordinator)
        }
        if let index = OCRTranslationTarget.allCases.firstIndex(of: model.target) {
            popup.selectItem(at: index)
        }
        popup.toolTip = model.state.text("选择目标语言", "Choose target language")
    }

    private func rebuild(_ popup: NSPopUpButton, coordinator: Coordinator) {
        popup.removeAllItems()
        popup.addItems(withTitles: OCRTranslationTarget.allCases.map {
            $0.title(english: model.state.english)
        })
        coordinator.onChange = { model.selectTarget($0) }
        if let index = OCRTranslationTarget.allCases.firstIndex(of: model.target) {
            popup.selectItem(at: index)
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        var model: OCRResultModel
        var onChange: ((OCRTranslationTarget) -> Void)?
        init(model: OCRResultModel) {
            self.model = model
            self.onChange = { model.selectTarget($0) }
        }
        @objc func changed(_ sender: NSPopUpButton) {
            let targets = OCRTranslationTarget.allCases
            guard targets.indices.contains(sender.indexOfSelectedItem) else { return }
            onChange?(targets[sender.indexOfSelectedItem])
        }
    }
}

private struct OCRImagePane: View {
    @ObservedObject var model: OCRResultModel
    @StateObject private var zoom: ImageZoomState

    init(model: OCRResultModel) {
        self.model = model
        _zoom = StateObject(wrappedValue: ImageZoomState(actualSize: model.actualSize))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(model.state.text("原图", "Original image")).font(.system(size: 11, weight: .semibold))
                Text("\(Int(model.pixelSize.width)) × \(Int(model.pixelSize.height)) px")
                    .font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                Spacer()
                Button { zoom.step(0.8) } label: { Image(systemName: "minus.magnifyingglass") }
                    .buttonStyle(.plain).hoverTip(model.state.text("缩小", "Zoom out"))
                    .accessibilityIdentifier("ocr.zoomOut")
                Text("\(Int((zoom.zoom * 100).rounded()))%")
                    .font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary).frame(width: 38)
                Button { zoom.step(1.25) } label: { Image(systemName: "plus.magnifyingglass") }
                    .buttonStyle(.plain).hoverTip(model.state.text("放大", "Zoom in"))
                    .accessibilityIdentifier("ocr.zoomIn")
                Button(model.state.text("适应窗口", "Fit")) { zoom.fit() }
                    .buttonStyle(.plain).font(.system(size: 10))
                    .hoverTip(model.state.text("适应窗口", "Fit to window"))
                    .accessibilityIdentifier("ocr.fit")
                Button(model.state.text("实际大小", "Actual size")) { zoom.actual() }
                    .buttonStyle(.plain).font(.system(size: 10))
                    .hoverTip(model.state.text("实际大小", "Actual size"))
                    .accessibilityIdentifier("ocr.actual")
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            Divider()
            GeometryReader { geo in
                ScrollView([.horizontal, .vertical]) {
                    Image(nsImage: model.image)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: max(1, model.actualSize.width * zoom.zoom),
                               height: max(1, model.actualSize.height * zoom.zoom))
                        .frame(minWidth: geo.size.width, minHeight: geo.size.height, alignment: .center)
                }
                .background(Color.black.opacity(0.06))
                .onAppear { zoom.updateViewport(geo.size) }
                .onChange(of: geo.size) { _, next in zoom.updateViewport(next) }
            }
        }
    }
}

private struct OCRTextPane: View {
    @ObservedObject var model: OCRResultModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch model.recognition {
            case .recognizing:
                centered {
                    ProgressView()
                    Text(model.state.text("正在识别文字…", "Recognizing text…")).font(.system(size: 12)).foregroundStyle(.secondary)
                }
            case .empty:
                centered {
                    Image(systemName: "text.badge.xmark").font(.system(size: 28)).foregroundStyle(.secondary)
                    Text(model.state.text("未识别到文字", "No text was recognized")).font(.system(size: 13, weight: .medium))
                    Text(model.state.text("原图已保留，可重试或直接翻译为空。", "The image is kept. Try recognition again."))
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                    retryButton
                }
            case .failed(let message):
                centered {
                    Image(systemName: "exclamationmark.triangle").font(.system(size: 28)).foregroundStyle(.orange)
                    Text(model.state.text("识别失败", "Recognition failed")).font(.system(size: 13, weight: .medium))
                    Text(message).font(.system(size: 11)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    retryButton
                }
            case .success:
                originalSection
                if model.showsTranslation { translationSection }
            }
        }
        .padding(14)
    }

    private var originalSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(model.state.text("原文", "Original")).font(.system(size: 11, weight: .semibold))
                Text(model.state.text("可编辑", "editable")).font(.system(size: 10)).foregroundStyle(.secondary)
                if let source = model.sourceLabel {
                    Text(model.state.text("检测为 \(source)", "Detected: \(source)"))
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                }
                Spacer()
            }
            TextEditor(text: Binding(get: { model.text }, set: { model.updateText($0) }))
                .font(.system(size: 12.5, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(7)
                .background(Color.primary.opacity(0.045), in: .rect(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.09), lineWidth: 1))
                .accessibilityIdentifier("ocr.text")
                .frame(minHeight: model.showsTranslation ? 120 : 220, maxHeight: .infinity)
        }
    }

    private var translationSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(model.state.text("译文", "Translation")).font(.system(size: 11, weight: .semibold))
                if let source = model.sourceLabel, model.translationState == .success {
                    Text(model.state.text("\(source) → \(model.target.title(english: model.state.english))",
                                          "\(source) → \(model.target.title(english: model.state.english))"))
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                }
                Spacer()
                translationStatus
            }
            Group {
                switch model.translationState {
                case .idle:
                    translationPlaceholder(model.state.text("点击上方“翻译”生成译文。", "Choose Translate above to generate a translation."))
                case .preparing:
                    translationPlaceholder(model.downloadHint
                        ? model.state.text("本机尚未安装\(model.target.title(english: model.state.english))语言包。macOS 会弹出下载确认，完成后自动继续翻译。",
                                           "The \(model.target.title(english: model.state.english)) language pack is not installed. macOS will ask to download it, then continue automatically.")
                        : model.state.text("正在准备翻译…", "Preparing translation…"), busy: true)
                case .translating:
                    translationPlaceholder(model.state.text("正在翻译…", "Translating…"), busy: true)
                case .success:
                    TextEditor(text: Binding(get: { model.translation }, set: { model.updateTranslation($0) }))
                        .font(.system(size: 12.5))
                        .scrollContentBackground(.hidden)
                        .padding(7)
                        .background(Color(nsColor: AnnotationPalette.accent).opacity(0.07), in: .rect(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(nsColor: AnnotationPalette.accent).opacity(0.25), lineWidth: 1))
                        .accessibilityIdentifier("ocr.translationText")
                case .unsupported(let message):
                    translationError(message, retry: false)
                case .failed(let message):
                    translationError(message, retry: true)
                }
            }
            .frame(minHeight: 110, maxHeight: .infinity)
            if model.downloadHint {
                Text(model.state.text("语言包由 macOS 下载；仅发送识别文字，截图不会上传。",
                                      "The language pack is downloaded by macOS; only recognized text is sent, never the screenshot."))
                    .font(.system(size: 10)).foregroundStyle(.orange)
            }
        }
    }

    private func translationPlaceholder(_ message: String, busy: Bool = false) -> some View {
        VStack(spacing: 8) {
            if busy { ProgressView().controlSize(.small) }
            Text(message).font(.system(size: 11)).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.primary.opacity(0.035), in: .rect(cornerRadius: 8))
    }

    private func translationError(_ message: String, retry: Bool) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "exclamationmark.bubble").font(.system(size: 22)).foregroundStyle(.orange)
            Text(message).font(.system(size: 11)).foregroundStyle(.secondary).multilineTextAlignment(.center)
            if retry {
                Button(model.state.text("重试翻译", "Retry translation")) { model.requestTranslation() }
                    .controlSize(.small)
                    .hoverTip(model.state.text("重试翻译", "Retry translation"))
                    .accessibilityIdentifier("ocr.retryTranslation")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var translationStatus: some View {
        switch model.translationState {
        case .success:
            Label(model.state.text("完成", "Done"), systemImage: "checkmark.circle.fill")
                .font(.system(size: 10)).foregroundStyle(.green)
        case .preparing, .translating:
            ProgressView().controlSize(.mini)
        case .unsupported:
            Label(model.state.text("不支持", "Unsupported"), systemImage: "exclamationmark.triangle").font(.system(size: 10)).foregroundStyle(.orange)
        case .failed:
            Label(model.state.text("失败", "Failed"), systemImage: "xmark.circle").font(.system(size: 10)).foregroundStyle(.red)
        case .idle:
            EmptyView()
        }
    }

    private var retryButton: some View {
        Button(model.state.text("重试识别", "Retry recognition")) { model.runOCR() }
            .controlSize(.small)
            .hoverTip(model.state.text("重试识别", "Retry recognition"))
            .accessibilityIdentifier("ocr.retry")
    }

    private func centered<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 10) { content() }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

@MainActor
private final class ImageZoomState: ObservableObject {
    @Published var zoom: CGFloat = 1
    @Published private(set) var mode: Mode = .fit
    enum Mode { case fit, manual }
    private let actualSize: NSSize
    private var viewport = CGSize.zero

    init(actualSize: NSSize) {
        self.actualSize = actualSize
    }

    func updateViewport(_ size: CGSize) {
        viewport = size
        if mode == .fit { applyFit() }
    }

    func fit() {
        mode = .fit
        applyFit()
    }

    func actual() {
        mode = .manual
        zoom = 1
    }

    func step(_ factor: CGFloat) {
        mode = .manual
        zoom = min(8, max(0.05, zoom * factor))
    }

    private func applyFit() {
        guard viewport.width > 1, viewport.height > 1, actualSize.width > 1, actualSize.height > 1 else { return }
        let scale = min(viewport.width / actualSize.width, viewport.height / actualSize.height) * 0.96
        zoom = min(8, max(0.05, scale))
    }
}
