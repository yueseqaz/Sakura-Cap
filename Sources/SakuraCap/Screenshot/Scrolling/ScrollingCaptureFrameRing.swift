//
//  ScrollingCaptureFrameRing.swift
//  Rockshot
//
//  Bounded frame history shared by scrolling capture preview and commit lanes.
//

import CoreGraphics
import Foundation

enum ScrollingCaptureCommitFrameSource {
  case stream
  case stillFallback
}

struct ScrollingCaptureFrame {
  let sequenceNumber: Int
  let image: CGImage
  let capturedAt: TimeInterval
  let motionScore: Double?

  var pixelWidth: Int { image.width }
  var pixelHeight: Int { image.height }
}

final class ScrollingCaptureFrameRing {
  private let capacity: Int
  private let byteBudget: Int
  private(set) var lastInspectedSequenceNumber: Int?
  private(set) var frames: [ScrollingCaptureFrame] = []
  private(set) var lastCommittedSequenceNumber: Int?

  init(capacity: Int = 8, byteBudget: Int = 128 * 1024 * 1024) {
    self.byteBudget = max(1, byteBudget)
    self.capacity = max(1, capacity)
  }

  var latest: ScrollingCaptureFrame? {
    frames.last
  }

  @discardableResult
  func append(_ frame: ScrollingCaptureFrame) -> ScrollingCaptureFrame {
    frames.append(frame)
    // Frame dimensions are fixed for a session. When a commit is busy,
    // preserve early bridges and thin the tightest interior interval first.
    let limit = min(capacity, max(2, byteBudget / max(1, frame.image.bytesPerRow * frame.pixelHeight)))
    while frames.count > limit {
      if limit < 3 || frames[0].sequenceNumber <= (lastInspectedSequenceNumber ?? 0) {
        frames.removeFirst()
      } else {
        var victim = 1, smallest = TimeInterval.infinity
        for i in 1..<(frames.count - 1) {
          let gap = frames[i + 1].capturedAt - frames[i - 1].capturedAt
          if gap < smallest { victim = i; smallest = gap }
        }
        frames.remove(at: victim)
      }
    }
    return frame
  }

  func latestFrame(after sequenceNumber: Int?) -> ScrollingCaptureFrame? {
    guard let sequenceNumber else { return latest }
    return frames.last { $0.sequenceNumber > sequenceNumber }
  }

  func latestFrame(
    capturedAfter timestamp: TimeInterval,
    afterSequenceNumber sequenceNumber: Int?
  ) -> ScrollingCaptureFrame? {
    frames.last { frame in
      frame.capturedAt > timestamp
        && (sequenceNumber.map { frame.sequenceNumber > $0 } ?? true)
    }
  }

  /// Inspected frames need not be re-probed on every subsequent failure.
  /// The stitcher's last accepted raster remains the alignment anchor.
  func inspect(through sequence: Int?) -> [ScrollingCaptureFrame] {
    let end = sequence ?? latest?.sequenceNumber ?? 0
    let start = lastInspectedSequenceNumber ?? 0
    let batch = frames.filter { $0.sequenceNumber > start && $0.sequenceNumber < end + (sequence == nil ? 1 : 0) }
    lastInspectedSequenceNumber = max(start, end)
    return batch
  }

  func markCommitted(sequenceNumber: Int?) {
    guard let sequenceNumber else { return }
    lastCommittedSequenceNumber = max(lastCommittedSequenceNumber ?? sequenceNumber, sequenceNumber)
  }

  func reset() {
    frames.removeAll()
    lastCommittedSequenceNumber = nil
    lastInspectedSequenceNumber = nil
  }
}

/// Samples the whole viewport so freshly delivered animation frames are not
/// mistaken for a settled page. Re-observing an unchanged frame is intentional:
/// ScreenCaptureKit can stop publishing when the desktop is idle.
struct ScrollingCaptureFrameStability {
  private var previousPixels: [UInt8]?
  private var lastChangedAt: TimeInterval?
  static let quietInterval: TimeInterval = 0.10

  mutating func observe(_ image: CGImage, at time: TimeInterval) -> Bool {
    let size = 64
    var pixels = [UInt8](repeating: 0, count: size * size)
    let drew = pixels.withUnsafeMutableBytes { buffer -> Bool in
      guard let context = CGContext(
        data: buffer.baseAddress,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: size,
        space: CGColorSpaceCreateDeviceGray(),
        bitmapInfo: CGImageAlphaInfo.none.rawValue
      ) else { return false }
      context.interpolationQuality = .low
      context.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
      return true
    }
    guard drew else { return false }
    if let previousPixels {
      let difference = zip(pixels, previousPixels).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
      if Double(difference) / Double(pixels.count) > 0.5 {
        lastChangedAt = time
      }
    } else {
      lastChangedAt = time
    }
    previousPixels = pixels
    return time - (lastChangedAt ?? time) >= Self.quietInterval
  }
}
