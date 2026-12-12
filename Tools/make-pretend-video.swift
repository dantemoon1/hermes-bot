// Writes the pretend gateway's made-up video, Tools/pretend/watering.mp4: three seconds of a
// green drop falling over a pale ground, drawn here frame by frame, with no sound. Run it
// again only to change the clip:
//
//     swift Tools/make-pretend-video.swift Tools/pretend/watering.mp4
import AVFoundation
import CoreGraphics
import CoreVideo
import Foundation

let out = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "watering.mp4")
try? FileManager.default.removeItem(at: out)
let width = 480, height = 270, fps: Int32 = 24, frames = 72
let writer = try AVAssetWriter(outputURL: out, fileType: .mp4)
let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
    AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
    AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 250_000],
])
let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB, kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
])
writer.add(input)
writer.startWriting()
writer.startSession(atSourceTime: .zero)
for frame in 0..<frames {
    while !input.isReadyForMoreMediaData { usleep(1000) }
    var buffer: CVPixelBuffer?
    CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
    let pixels = buffer!
    CVPixelBufferLockBaseAddress(pixels, [])
    let context = CGContext(data: CVPixelBufferGetBaseAddress(pixels), width: width, height: height, bitsPerComponent: 8,
                            bytesPerRow: CVPixelBufferGetBytesPerRow(pixels), space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue)!
    let t = CGFloat(frame) / CGFloat(frames)
    context.setFillColor(CGColor(red: 0.93, green: 0.95, blue: 0.91, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    // The ground, and three beds.
    context.setFillColor(CGColor(red: 0.55, green: 0.42, blue: 0.30, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: 60))
    for bed in 0..<3 {
        context.setFillColor(CGColor(red: 0.36, green: 0.62, blue: 0.40, alpha: 1))
        context.fill(CGRect(x: 60 + bed * 140, y: 60, width: 100, height: 26))
    }
    // A drop falling over the middle bed, again and again.
    let fall = (t * 3).truncatingRemainder(dividingBy: 1)
    context.setFillColor(CGColor(red: 0.24, green: 0.48, blue: 0.85, alpha: 1))
    context.fillEllipse(in: CGRect(x: CGFloat(width) / 2 - 12, y: CGFloat(height) - 30 - fall * CGFloat(height - 120), width: 24, height: 30))
    CVPixelBufferUnlockBaseAddress(pixels, [])
    adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: fps))
}
input.markAsFinished()
let done = DispatchSemaphore(value: 0)
writer.finishWriting { done.signal() }
done.wait()
if writer.status != .completed { fatalError("\(writer.error.map(String.init(describing:)) ?? "not written")") }
print(out.path)
