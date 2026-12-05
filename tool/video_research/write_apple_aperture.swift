import AVFoundation
import CoreVideo
import Foundation

// Independent authoring control for crop_album.py. Each frame has the same four color quadrants.
@main
struct AppleApertureProbe {
    static func main() async throws {
        guard CommandLine.arguments.count == 3,
              let vertical = Int(CommandLine.arguments[2]),
              [-32, 32].contains(vertical) else {
            print("Usage: apple-aperture-probe output.mp4 32|-32")
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let output = URL(fileURLWithPath: CommandLine.arguments[1])
        let width = 640
        let height = 368
        let aperture = [
            AVVideoCleanApertureWidthKey: 320,
            AVVideoCleanApertureHeightKey: 224,
            AVVideoCleanApertureHorizontalOffsetKey: 64,
            AVVideoCleanApertureVerticalOffsetKey: vertical,
        ]
        let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCleanApertureKey: aperture,
        ])
        let adapter = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        guard let pool = adapter.pixelBufferPool else { throw CocoaError(.fileWriteUnknown) }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess,
              let frame = buffer else { throw CocoaError(.fileWriteUnknown) }

        CVPixelBufferLockBaseAddress(frame, [])
        let base = CVPixelBufferGetBaseAddress(frame)!.assumingMemoryBound(to: UInt32.self)
        let stride = CVPixelBufferGetBytesPerRow(frame) / 4
        let colors: [UInt32] = [0xFFFF0000, 0xFF00FF00, 0xFF0000FF, 0xFFFFFF00]
        for y in 0..<height {
            for x in 0..<width {
                let row = y / (height / 2)
                let column = x / (width / 2)
                base[y * stride + x] = colors[row * 2 + column]
            }
        }
        CVPixelBufferUnlockBaseAddress(frame, [])

        for index in 0..<150 {
            while !input.isReadyForMoreMediaData, writer.status == .writing {
                try await Task.sleep(for: .milliseconds(2))
            }
            let time = CMTime(value: Int64(index), timescale: 30)
            guard adapter.append(frame, withPresentationTime: time) else {
                throw writer.error ?? CocoaError(.fileWriteUnknown)
            }
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }
}
