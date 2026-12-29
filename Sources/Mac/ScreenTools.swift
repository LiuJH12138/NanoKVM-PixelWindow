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
        case .encodeFailed: return "无法编码截图图像。"
        case .noTextFound: return "所选画面中未识别到文字。"
        }
    }
}

struct ScreenOCRResult: Equatable {
    let text: String
    let lines: [String]
    let items: [AutomationOCRItem]
}

struct SavedImageInfo: Equatable {
    let url: URL
    let width: Int
    let height: Int
    let format: ScreenshotFormat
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

    /// Proportionally downscale an image so its longest side does not exceed `maxDimension`.
    static func resized(_ image: CGImage, maxDimension: Int) -> CGImage {
        let longSide = max(image.width, image.height)
        guard maxDimension > 0, longSide > maxDimension else { return image }
        let scale = Double(maxDimension) / Double(longSide)
        let w = max(1, Int((Double(image.width) * scale).rounded()))
        let h = max(1, Int((Double(image.height) * scale).rounded()))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return image
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage() ?? image
    }

    /// Pure RGBA8 pixel buffer black-frame check (every RGB sample <= 8).
    static func isBlackSample(_ rgba: [UInt8], threshold: UInt8 = 8) -> Bool {
        guard rgba.count >= 4, rgba.count.isMultiple(of: 4) else { return false }
        var i = 0
        while i < rgba.count {
            if rgba[i] > threshold || rgba[i + 1] > threshold || rgba[i + 2] > threshold {
                return false
            }
            i += 4
        }
        return true
    }

    /// Fast (<0.1 ms) black-frame detector via 32x18 downsampled RGBA8 thumbnail.
    static func isBlackFrame(_ image: CGImage) -> Bool {
        let w = 32, h = 18
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let ok = pixels.withUnsafeMutableBytes { buf -> Bool in
            guard let base = buf.baseAddress,
                  let ctx = CGContext(data: base, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                return false
            }
            ctx.interpolationQuality = .low
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? isBlackSample(pixels) : false
    }

    /// Low-overhead 64x36 grayscale visual fingerprint for `wait-change` / `wait-stable`.
    static func frameFingerprint(_ image: CGImage, normalizedCrop: CGRect? = nil) -> [UInt8]? {
        let target: CGImage
        if let normalizedCrop {
            guard let cropped = crop(image, normalizedRect: normalizedCrop) else { return nil }
            target = cropped
        } else {
            target = image
        }
        let w = 64, h = 36
        var gray = [UInt8](repeating: 0, count: w * h)
        let ok = gray.withUnsafeMutableBytes { buf -> Bool in
            guard let base = buf.baseAddress,
                  let ctx = CGContext(data: base, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
                return false
            }
            ctx.interpolationQuality = .low
            ctx.draw(target, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? gray : nil
    }

    /// Compare two equal-sized grayscale fingerprints. Returns `(differ, diffScore)` where
    /// `diffScore` is the fraction of cells whose luma changed by at least `pixelDelta`.
    static func framesDiffer(_ a: [UInt8], _ b: [UInt8],
                             threshold: Double = AutomationProtocol.defaultDiffThreshold,
                             pixelDelta: Int = 10) -> (differ: Bool, diffScore: Double) {
        guard !a.isEmpty, a.count == b.count else { return (false, 0) }
        var changed = 0
        for i in 0..<a.count {
            if abs(Int(a[i]) - Int(b[i])) >= pixelDelta {
                changed += 1
            }
        }
        let score = (Double(changed) / Double(a.count) * 10000.0).rounded() / 10000.0
        return (score >= threshold, score)
    }

    private static func encodeImageRepresentations(_ image: CGImage) -> (png: Data, tiff: Data?)? {
        let rep = NSBitmapImageRep(cgImage: image)
        guard let png = rep.representation(using: .png, properties: [:]) else { return nil }
        return (png, rep.tiffRepresentation)
    }

    static func encodeImage(_ image: CGImage, format: ScreenshotFormat, quality: Double = 0.85) -> Data? {
        let rep = NSBitmapImageRep(cgImage: image)
        switch format {
        case .png:
            return rep.representation(using: .png, properties: [:])
        case .jpeg:
            let q = min(1.0, max(0.1, quality))
            return rep.representation(using: .jpeg, properties: [.compressionFactor: NSNumber(value: q)])
        }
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
        guard let png = encodeImage(image, format: .png) else {
            throw ScreenToolsError.encodeFailed
        }
        try png.write(to: url, options: .atomic)
        return url
    }

    static func savePNGAsync(_ image: CGImage, toExactURL url: URL,
                             completion: @escaping @MainActor (Result<URL, Error>) -> Void) {
        saveImageAsync(image, toExactURL: url, format: .png) { result in
            completion(result.map(\.url))
        }
    }

    static func saveImageAsync(_ image: CGImage, toExactURL url: URL,
                               format: ScreenshotFormat = .png,
                               quality: Double = AutomationProtocol.defaultJPEGQuality,
                               maxDimension: Int? = nil,
                               completion: @escaping @MainActor (Result<SavedImageInfo, Error>) -> Void) {
        ioQueue.async {
            let result = Result<SavedImageInfo, Error> {
                let outputImage = maxDimension.map { resized(image, maxDimension: $0) } ?? image
                let parent = url.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
                guard let encoded = encodeImage(outputImage, format: format, quality: quality) else {
                    throw ScreenToolsError.encodeFailed
                }
                try encoded.write(to: url, options: .atomic)
                return SavedImageInfo(url: url, width: outputImage.width, height: outputImage.height, format: format)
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

    private static func sampleCornerColor(_ image: CGImage) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
        var pixel = [UInt8](repeating: 255, count: 4)
        let ok = pixel.withUnsafeMutableBytes { buf -> Bool in
            guard let base = buf.baseAddress,
                  let ctx = CGContext(data: base, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                return false
            }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        guard ok else { return (1, 1, 1) }
        return (CGFloat(pixel[0]) / 255.0, CGFloat(pixel[1]) / 255.0, CGFloat(pixel[2]) / 255.0)
    }

    /// Upscale small crops AND add a uniform margin border around the image so glyphs flush
    /// against the left/top/right/bottom crop edge are not clipped by Apple Vision.
    static func preparedForOCRWithPadding(_ image: CGImage, padding: Int = 16) -> (image: CGImage, contentRectNormalized: CGRect) {
        let upscaled = preparedForOCR(image)
        let minSide = min(image.width, image.height)
        guard minSide < 600, padding > 0 else {
            return (upscaled, CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        let pad = padding
        let totalW = upscaled.width + pad * 2
        let totalH = upscaled.height + pad * 2
        guard let ctx = CGContext(data: nil, width: totalW, height: totalH, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return (upscaled, CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        let bg = sampleCornerColor(upscaled)
        ctx.setFillColor(red: bg.r, green: bg.g, blue: bg.b, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: totalW, height: totalH))
        ctx.interpolationQuality = .high
        ctx.draw(upscaled, in: CGRect(x: pad, y: pad, width: upscaled.width, height: upscaled.height))
        guard let padded = ctx.makeImage() else {
            return (upscaled, CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        let rect = CGRect(
            x: CGFloat(pad) / CGFloat(totalW),
            y: CGFloat(pad) / CGFloat(totalH),
            width: CGFloat(upscaled.width) / CGFloat(totalW),
            height: CGFloat(upscaled.height) / CGFloat(totalH)
        )
        return (padded, rect)
    }

    /// Map a Vision normalized bottom-left bounding box from padded canvas space back to
    /// the original unpadded crop normalized space `[0, 1] x [0, 1]`.
    static func unmapPaddedVisionBox(_ box: CGRect, contentRectNormalized content: CGRect) -> CGRect {
        guard content.width > 0, content.height > 0 else { return box }
        let x0 = min(max(0.0, (box.minX - content.minX) / content.width), 1.0)
        let y0 = min(max(0.0, (box.minY - content.minY) / content.height), 1.0)
        let x1 = min(max(x0, (box.maxX - content.minX) / content.width), 1.0)
        let y1 = min(max(y0, (box.maxY - content.minY) / content.height), 1.0)
        return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    /// Pre-load Vision OCR CoreML models on a low-priority background thread after launch
    /// to eliminate 30s+ cold-start latency on the first CLI OCR call.
    static func warmUpOCR() {
        DispatchQueue.global(qos: .utility).async {
            ocrQueue.async {
                guard let ctx = CGContext(data: nil, width: 64, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                      let dummy = ctx.makeImage() else { return }
                let handler = VNImageRequestHandler(cgImage: dummy, options: [:])
                for level: VNRequestTextRecognitionLevel in [.fast, .accurate] {
                    let req = VNRecognizeTextRequest()
                    req.recognitionLevel = level
                    req.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
                    try? handler.perform([req])
                }
            }
        }
    }

    static func recognizeText(in image: CGImage, normalizedCrop: CGRect? = nil,
                              completion: @escaping @MainActor (Result<String, Error>) -> Void) {
        recognizeTextDetailed(in: image, normalizedCrop: normalizedCrop, level: .accurate) { result in
            completion(result.map(\.text))
        }
    }

    static func recognizeTextDetailed(in image: CGImage, normalizedCrop: CGRect? = nil,
                                      level: OCRRecognitionLevel = .accurate,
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
            let (prepared, contentRect) = preparedForOCRWithPadding(target)
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = (level == .fast) ? .fast : .accurate
            request.usesLanguageCorrection = (level == .accurate)
            request.automaticallyDetectsLanguage = true
            request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
            request.minimumTextHeight = 0.0
            let handler = VNImageRequestHandler(cgImage: prepared, options: [:])
            do {
                try handler.perform([request])
                let observations = request.results ?? []
                let rawItems: [(String, CGRect)] = observations.compactMap { obs in
                    guard let candidate = obs.topCandidates(1).first else { return nil }
                    let box = unmapPaddedVisionBox(obs.boundingBox, contentRectNormalized: contentRect)
                    return (candidate.string, box)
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
