import AppKit
import Foundation
import UniformTypeIdentifiers
import Vision

enum ScreenToolsError: LocalizedError {
    case noFrame
    case emptySelection
    case encodeFailed
    case noTextFound

    var errorDescription: String? {
        switch self {
        case .noFrame: return "未能获取当前视频帧，请确认画面在线后重试。"
        case .emptySelection: return "所选区域过小，未能裁剪画面。"
        case .encodeFailed: return "无法编码 PNG 截图。"
        case .noTextFound: return "所选画面中未识别到文字。"
        }
    }
}

struct ScreenOCRResult: Equatable {
    let text: String
    let lines: [String]
    let items: [AutomationOCRItem]
}

enum ScreenTools {
    private static let ocrQueue = DispatchQueue(label: "local.nanokvm.ocr", qos: .userInitiated)
    private static let ioQueue = DispatchQueue(label: "local.nanokvm.screenshot.io", qos: .userInitiated)

    enum CopyResult { case copied, changed, failed }

    @MainActor
    static func copyOCR(_ text: String, to board: NSPasteboard, ifUnchanged count: Int? = nil) -> CopyResult {
        if let count, board.changeCount != count { return .changed }
        board.clearContents()
        return board.setString(text, forType: .string) ? .copied : .failed
    }

    /// Compute the exact integer pixel crop rectangle for a normalized top-left rect [0, 1].
    static func cropPixelRect(imageWidth: Int, imageHeight: Int, normalizedRect: CGRect) -> CGRect? {
        let w = CGFloat(imageWidth), h = CGFloat(imageHeight)
        guard w > 0, h > 0,
              normalizedRect.minX.isFinite, normalizedRect.minY.isFinite,
              normalizedRect.width.isFinite, normalizedRect.height.isFinite,
              normalizedRect.width > 0, normalizedRect.height > 0 else { return nil }
        let x = max(0, min(w - 1, (normalizedRect.minX * w).rounded(.down)))
        let y = max(0, min(h - 1, (normalizedRect.minY * h).rounded(.down)))
        let cw = max(1, min(w - x, (normalizedRect.width * w).rounded(.up)))
        let ch = max(1, min(h - y, (normalizedRect.height * h).rounded(.up)))
        return CGRect(x: x, y: y, width: cw, height: ch)
    }

    /// Crop a CGImage using a normalized top-left rectangle [0, 1].
    static func crop(_ image: CGImage, normalizedRect: CGRect) -> CGImage? {
        guard let rect = cropPixelRect(imageWidth: image.width, imageHeight: image.height,
                                       normalizedRect: normalizedRect) else { return nil }
        return image.cropping(to: rect)
    }

    private static func encodeImageRepresentations(_ image: CGImage) -> (png: Data, tiff: Data?)? {
        let rep = NSBitmapImageRep(cgImage: image)
        guard let png = rep.representation(using: .png, properties: [:]) else { return nil }
        return (png, rep.tiffRepresentation)
    }

    @MainActor
    @discardableResult
    static func copyImageToPasteboard(_ image: CGImage) -> Bool {
        guard let encoded = encodeImageRepresentations(image) else { return false }
        return writeEncodedImageToPasteboard(encoded.png, tiff: encoded.tiff)
    }

    /// Encode PNG/TIFF off the main thread before writing to the system pasteboard.
    static func copyImageToPasteboardAsync(_ image: CGImage,
                                           shouldWrite: @escaping @MainActor () -> Bool = { true },
                                           completion: @escaping @MainActor (Bool) -> Void) {
        ioQueue.async {
            let encoded = encodeImageRepresentations(image)
            DispatchQueue.main.async {
                guard shouldWrite() else { return }
                guard let encoded else { completion(false); return }
                completion(writeEncodedImageToPasteboard(encoded.png, tiff: encoded.tiff))
            }
        }
    }

    @MainActor
    private static func writeEncodedImageToPasteboard(_ png: Data, tiff: Data?) -> Bool {
        let board = NSPasteboard.general
        board.clearContents()
        let item = NSPasteboardItem()
        item.setData(png, forType: .png)
        if let tiff { item.setData(tiff, forType: .tiff) }
        return board.writeObjects([item])
    }

    static func savePNGAsync(_ image: CGImage, to directory: URL? = nil, date: Date = Date(),
                             completion: @escaping @MainActor (Result<URL, Error>) -> Void) {
        ioQueue.async {
            let result = Result { try savePNG(image, to: directory, date: date) }
            DispatchQueue.main.async { completion(result) }
        }
    }

    static func screenshotsDirectory() -> URL {
        let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures", isDirectory: true)
        return pictures.appendingPathComponent("NanoKVM 截图", isDirectory: true)
    }

    static func savePNG(_ image: CGImage, to directory: URL? = nil, date: Date = Date()) throws -> URL {
        let targetDir = directory ?? screenshotsDirectory()
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let stem = "NanoKVM-\(formatter.string(from: date))"
        var url = targetDir.appendingPathComponent("\(stem).png")
        var suffix = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = targetDir.appendingPathComponent("\(stem)-\(suffix).png")
            suffix += 1
        }
        let rep = NSBitmapImageRep(cgImage: image)
        guard let png = rep.representation(using: .png, properties: [:]) else {
            throw ScreenToolsError.encodeFailed
        }
        try png.write(to: url, options: .atomic)
        return url
    }

    static func savePNGAsync(_ image: CGImage, toExactURL url: URL,
                             completion: @escaping @MainActor (Result<URL, Error>) -> Void) {
        ioQueue.async {
            let result = Result<URL, Error> {
                let parent = url.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
                let rep = NSBitmapImageRep(cgImage: image)
                guard let png = rep.representation(using: .png, properties: [:]) else {
                    throw ScreenToolsError.encodeFailed
                }
                try png.write(to: url, options: .atomic)
                return url
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    /// Group Vision observations (bottom-left normalized boxes) into visual rows in
    /// top-to-bottom, left-to-right reading order.
    private static func groupOCRRows(_ items: [(text: String, box: CGRect)]) -> [[(text: String, box: CGRect)]] {
        let nonEmpty = items.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !nonEmpty.isEmpty else { return [] }
        let sortedByY = nonEmpty.sorted { $0.box.midY > $1.box.midY }
        var rows: [[(text: String, box: CGRect)]] = []
        for item in sortedByY {
            if let lastIndex = rows.indices.last,
               let anchor = rows[lastIndex].first {
                let tolerance = max(anchor.box.height, item.box.height) * 0.55
                if abs(anchor.box.midY - item.box.midY) <= max(tolerance, 0.008) {
                    rows[lastIndex].append(item)
                    continue
                }
            }
            rows.append([item])
        }
        return rows.map { $0.sorted { $0.box.minX < $1.box.minX } }
    }

    /// Sort Vision observations (bottom-left normalized boxes) in top-to-bottom, left-to-right reading order
    /// and join observations that share the same visual line.
    static func assembleOCRLines(_ items: [(text: String, box: CGRect)]) -> String {
        let rows = groupOCRRows(items)
        guard !rows.isEmpty else { return "" }
        return rows.map { row in
            row.map(\.text).joined(separator: " ")
        }.joined(separator: "\n")
    }

    /// Assemble full text, lines, and structured full-frame bounding boxes from Vision observations.
    static func assembleOCRResult(_ observations: [(text: String, box: CGRect)],
                                  imageWidth: Int, imageHeight: Int,
                                  cropPixelRect: CGRect? = nil) -> ScreenOCRResult {
        let rows = groupOCRRows(observations)
        guard !rows.isEmpty else {
            return ScreenOCRResult(text: "", lines: [], items: [])
        }
        let lines = rows.map { row in
            row.map(\.text).joined(separator: " ")
        }
        let items = rows.flatMap { row in
            row.map { obs in
                AutomationProtocol.convertVisionBox(
                    text: obs.text,
                    visionBox: obs.box,
                    fullWidth: imageWidth,
                    fullHeight: imageHeight,
                    cropPixelRect: cropPixelRect
                )
            }
        }
        return ScreenOCRResult(text: lines.joined(separator: "\n"), lines: lines, items: items)
    }

    /// Upscale small 1x capture crops so Apple Vision detects isolated single-character
    /// glyphs (e.g. `A\tB` in 1080p Notepad) instead of discarding them as sub-threshold noise.
    static func preparedForOCR(_ image: CGImage) -> CGImage {
        let minSide = min(image.width, image.height)
        let factor: Int
        if minSide < 160 { factor = 3 }
        else if minSide < 600 { factor = 2 }
        else { return image }
        let w = min(image.width * factor, 3840)
        let h = min(image.height * factor, 2160)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return image
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage() ?? image
    }

    static func recognizeText(in image: CGImage, normalizedCrop: CGRect? = nil,
                              completion: @escaping @MainActor (Result<String, Error>) -> Void) {
        recognizeTextDetailed(in: image, normalizedCrop: normalizedCrop) { result in
            completion(result.map(\.text))
        }
    }

    static func recognizeTextDetailed(in image: CGImage, normalizedCrop: CGRect? = nil,
                                      completion: @escaping @MainActor (Result<ScreenOCRResult, Error>) -> Void) {
        let fullWidth = image.width
        let fullHeight = image.height
        let target: CGImage
        let appliedCropRect: CGRect?
        if let normalizedCrop {
            guard let pixelRect = cropPixelRect(imageWidth: fullWidth, imageHeight: fullHeight,
                                                normalizedRect: normalizedCrop),
                  let cropped = image.cropping(to: pixelRect) else {
                DispatchQueue.main.async { completion(.failure(ScreenToolsError.emptySelection)) }
                return
            }
            target = cropped
            appliedCropRect = pixelRect
        } else {
            target = image
            appliedCropRect = nil
        }
        ocrQueue.async {
            let prepared = preparedForOCR(target)
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            request.automaticallyDetectsLanguage = true
            request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
            request.minimumTextHeight = 0.0
            let handler = VNImageRequestHandler(cgImage: prepared, options: [:])
            do {
                try handler.perform([request])
                let observations = request.results ?? []
                let rawItems: [(String, CGRect)] = observations.compactMap { obs in
                    guard let candidate = obs.topCandidates(1).first else { return nil }
                    return (candidate.string, obs.boundingBox)
                }
                let assembled = assembleOCRResult(rawItems, imageWidth: fullWidth, imageHeight: fullHeight,
                                                  cropPixelRect: appliedCropRect)
                DispatchQueue.main.async {
                    if assembled.text.isEmpty { completion(.failure(ScreenToolsError.noTextFound)) }
                    else { completion(.success(assembled)) }
                }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }
}
