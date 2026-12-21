import AppKit
import AVFoundation
import CoreImage

enum FrameChecks {
    private struct Failure: Error, CustomStringConvertible { let description: String }
    private static func check(_ ok: Bool, _ message: String) throws {
        if !ok { throw Failure(description: message) }
    }

    static func runAll() throws {
        let w = 320, h = 180
        let context = CIContext(options: [.useSoftwareRenderer: true])
        let image = context.createCGImage(CIImage(color: .red), from: CGRect(x: 0, y: 0, width: w, height: h))!
        let jpeg = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [:])!
        func sample(_ bytes: Data) throws -> CMSampleBuffer {
            var block: CMBlockBuffer?
            try check(CMBlockBufferCreateEmpty(allocator: nil, capacity: 2, flags: 0, blockBufferOut: &block) == noErr,
                      "block allocation")
            for part in [bytes.prefix(3), bytes.dropFirst(3)] {
                let offset = CMBlockBufferGetDataLength(block!)
                try check(CMBlockBufferAppendMemoryBlock(block!, memoryBlock: nil, length: part.count,
                          blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                          dataLength: part.count, flags: 0) == noErr, "block append")
                try check(part.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block!,
                          offsetIntoDestination: offset, dataLength: part.count) } == noErr, "copy JPEG fixture")
            }
            var format: CMVideoFormatDescription?
            try check(CMVideoFormatDescriptionCreate(allocator: nil, codecType: kCMVideoCodecType_JPEG,
                      width: Int32(w), height: Int32(h), extensions: nil, formatDescriptionOut: &format) == noErr, "format")
            var result: CMSampleBuffer?
            var size = bytes.count
            try check(CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format,
                      sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1,
                      sampleSizeArray: &size, sampleBufferOut: &result) == noErr, "compressed sample")
            return result!
        }
        let compressed = try sample(jpeg)
        let decoded = Capture.decodeFrame(compressed, context: context)
        try check(CMSampleBufferGetImageBuffer(compressed) == nil && decoded?.width == w && decoded?.height == h,
                  "split MJPEG decode lost native dimensions")
        let bad = try sample(Data([0xff, 0xd8, 0, 0, 1, 2]))
        try check(Capture.decodeFrame(bad, context: context) == nil, "accepted corrupt JPEG")
        let truncated = try sample(jpeg.dropLast(2))
        try check(Capture.decodeFrame(truncated, context: context) == nil, "accepted JPEG missing EOI")
        let padded = try sample(jpeg + Data(repeating: 0, count: 16))
        try check(Capture.decodeFrame(padded, context: context)?.width == w, "rejected padded MJPEG")
        var raw: CVPixelBuffer?
        try check(CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, nil, &raw) == kCVReturnSuccess, "raw buffer")
        var desc: CMVideoFormatDescription?
        try check(CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: raw!,
                  formatDescriptionOut: &desc) == noErr, "raw format")
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var rawSample: CMSampleBuffer?
        try check(CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: raw!, formatDescription: desc!,
                  sampleTiming: &timing, sampleBufferOut: &rawSample) == noErr, "raw sample")
        let uncompressed = Capture.decodeFrame(rawSample!, context: context)
        try check(uncompressed?.width == w && uncompressed?.height == h, "raw buffer regression")
    }
}
