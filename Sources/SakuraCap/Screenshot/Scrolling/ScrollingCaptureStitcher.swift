/**
 * [INPUT]: 依赖 ScrollingCaptureStickyEdges（识别顶底固定栏、毛玻璃栏与底角悬浮按钮及静态侧边栏）、
 *          ScrollingCaptureOverlap、ScrollingCaptureGlobalMatcher、ScrollingCaptureOffsetVerifier、ScrollingCaptureEdgeDimmingDetector 与 Vision。
 * [OUTPUT]: 提供 ScrollingCaptureStitcher、ScrollingCaptureStitchUpdate 及对齐结果类型。
 * [POS]: 滚动截图的纵向拼接核心。对每帧先剔除固定顶底栏与悬浮控件再做全局偏移匹配，
 *        并用未提交尾部缓冲保护底边渐隐与动态浮现的回到顶部按钮，最终输出无重影的长图。
 * [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
 */

import AppKit
import Foundation
import Vision

enum ScrollingCaptureMergeDirection {
  case unresolved
  case appendFromBottom
  case appendFromTop
}

enum ScrollingCaptureStitchOutcome {
  case initialized
  case appended(deltaY: Int)
  case ignoredNoMovement
  case ignoredAlignmentFailed
  case reachedHeightLimit
}

enum ScrollingCaptureStitchSafety: Equatable {
  case confirmed
  case tentative(reason: String)
  case unsafe(reason: String)

  var isUnsafe: Bool {
    if case .unsafe = self {
      return true
    }
    return false
  }
}

enum ScrollingCaptureAlignmentPath: String {
  case initialFrame = "initial-frame"
  case landmarks = "landmarks"
  case globalFFT = "global-fft"
  case fastGuided = "fast-guided"
  case guidedVision = "guided-vision"
  case recoveryVision = "recovery-vision"
  case noMovement = "no-movement"
  case duplicateBoundary = "duplicate-boundary"
  case alignmentFailed = "alignment-failed"
  case heightLimit = "height-limit"
}

struct ScrollingCaptureAlignmentDebugInfo {
  let path: ScrollingCaptureAlignmentPath
  let usedVisionEstimate: Bool
  let confidence: Double
  let pixelScore: Double?
  let totalScore: Double?
  let appendDeltaY: Int?
  let visionAgreementCount: Int
}

struct ScrollingCaptureStitchUpdate {
  let outcome: ScrollingCaptureStitchOutcome
  let mergedImage: CGImage?
  let acceptedFrameCount: Int
  let outputHeight: Int
  let matchFailureCount: Int
  let mergeDirection: ScrollingCaptureMergeDirection
  let likelyReachedBoundary: Bool
  let safety: ScrollingCaptureStitchSafety
  let alignmentDebug: ScrollingCaptureAlignmentDebugInfo?
  // A batch can append an intermediate frame even though the last sample
  // did not align. Deferred tiny steps and rebounds are already explained.
  var hasUnalignedTail: Bool = false
}

// Instances are confined to the coordinator's serial processing queue during capture.
final class ScrollingCaptureStitcher: @unchecked Sendable {
  private enum MatchSearchMode {
    case guided
    case recovery
  }

  private struct RasterImage {
    let width: Int
    let height: Int
    let bytesPerRow: Int
    let pixels: [UInt8]

    init?(cgImage: CGImage) {
      let width = cgImage.width
      let height = cgImage.height
      let bytesPerRow = width * 4
      var pixels = [UInt8](repeating: 0, count: height * bytesPerRow)
      let colorSpace = CGColorSpaceCreateDeviceRGB()
      let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

      let drew = pixels.withUnsafeMutableBytes { rawBuffer -> Bool in
        guard let baseAddress = rawBuffer.baseAddress else { return false }
        guard
          let context = CGContext(
            data: baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
          )
        else {
          return false
        }

        context.interpolationQuality = .none
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return true
      }

      guard drew else { return nil }

      self.width = width
      self.height = height
      self.bytesPerRow = bytesPerRow
      self.pixels = pixels
    }

    init(width: Int, height: Int, bytesPerRow: Int, pixels: [UInt8]) {
      self.width = width
      self.height = height
      self.bytesPerRow = bytesPerRow
      self.pixels = pixels
    }

    /// A copy of `rowCount` rows from `startRow`, so a committed strip does not
    /// keep the whole frame it was cut from alive.
    func rows(startRow: Int, rowCount: Int) -> RasterImage {
      let start = startRow * bytesPerRow
      let end = start + rowCount * bytesPerRow
      return RasterImage(
        width: width,
        height: rowCount,
        bytesPerRow: bytesPerRow,
        pixels: Array(pixels[start ..< end])
      )
    }

    func blockDifference(
      comparedTo other: RasterImage,
      startRow: Int,
      otherStartRow: Int,
      rowCount: Int,
      xStart: Int,
      xEnd: Int,
      columnStride: Int,
      rowStride: Int
    ) -> Double {
      guard rowCount > 0 else { return 255 }
      guard startRow >= 0, otherStartRow >= 0 else { return 255 }
      guard startRow + rowCount <= height, otherStartRow + rowCount <= other.height else { return 255 }

      let safeStart = max(0, xStart)
      let safeEnd = min(min(width, other.width), xEnd)
      guard safeStart < safeEnd else { return 255 }

      let safeColumnStride = max(1, columnStride)
      let safeRowStride = max(1, rowStride)
      var total = 0.0
      var count = 0

      for rowOffset in stride(from: 0, to: rowCount, by: safeRowStride) {
        let lhsOffset = (startRow + rowOffset) * bytesPerRow
        let rhsOffset = (otherStartRow + rowOffset) * other.bytesPerRow

        for x in stride(from: safeStart, to: safeEnd, by: safeColumnStride) {
          let lhsIndex = lhsOffset + x * 4
          let rhsIndex = rhsOffset + x * 4
          total += colorDifference(comparedTo: other, lhsIndex: lhsIndex, rhsIndex: rhsIndex)
          count += 1
        }
      }

      return count > 0 ? total / Double(count) : 255
    }

    func copyRows(
      startRow: Int,
      rowCount: Int,
      into destination: inout [UInt8],
      destinationRow: Int
    ) {
      guard rowCount > 0 else { return }

      for localRow in 0..<rowCount {
        let sourceIndex = (startRow + localRow) * bytesPerRow
        let destinationIndex = (destinationRow + localRow) * bytesPerRow
        destination[destinationIndex..<(destinationIndex + bytesPerRow)] =
          pixels[sourceIndex..<(sourceIndex + bytesPerRow)]
      }
    }

    func makeCGImage() -> CGImage? {
      Self.makeCGImage(width: width, height: height, bytesPerRow: bytesPerRow, pixels: pixels)
    }

    func makeLumaPlane() -> ScrollingCaptureLumaPlane {
      ScrollingCaptureLumaPlane(rgbaPixels: pixels, width: width, height: height, bytesPerRow: bytesPerRow)
    }

    func makeCroppedCGImage(
      xStart: Int,
      xEnd: Int,
      startRow: Int,
      rowCount: Int
    ) -> CGImage? {
      let safeXStart = max(0, xStart)
      let safeXEnd = min(width, xEnd)
      let safeStartRow = max(0, startRow)
      let safeRowCount = min(rowCount, height - safeStartRow)

      guard safeXStart < safeXEnd, safeRowCount > 0 else { return nil }

      let croppedWidth = safeXEnd - safeXStart
      let croppedBytesPerRow = croppedWidth * 4
      var croppedPixels = [UInt8](repeating: 0, count: safeRowCount * croppedBytesPerRow)

      for localRow in 0..<safeRowCount {
        let sourceIndex = (safeStartRow + localRow) * bytesPerRow + safeXStart * 4
        let destinationIndex = localRow * croppedBytesPerRow
        croppedPixels[destinationIndex..<(destinationIndex + croppedBytesPerRow)] =
          pixels[sourceIndex..<(sourceIndex + croppedBytesPerRow)]
      }

      return Self.makeCGImage(
        width: croppedWidth,
        height: safeRowCount,
        bytesPerRow: croppedBytesPerRow,
        pixels: croppedPixels
      )
    }

    static func makeCGImage(
      width: Int,
      height: Int,
      bytesPerRow: Int,
      pixels: [UInt8]
    ) -> CGImage? {
      let data = Data(pixels) as CFData
      guard let provider = CGDataProvider(data: data) else { return nil }

      let bitmapInfo = CGBitmapInfo(rawValue:
        CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
      )

      return CGImage(
        width: width,
        height: height,
        bitsPerComponent: 8,
        bitsPerPixel: 32,
        bytesPerRow: bytesPerRow,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: bitmapInfo,
        provider: provider,
        decode: nil,
        shouldInterpolate: false,
        intent: .defaultIntent
      )
    }

    private func colorDifference(comparedTo other: RasterImage, lhsIndex: Int, rhsIndex: Int) -> Double {
      let dr = abs(Int(pixels[lhsIndex]) - Int(other.pixels[rhsIndex]))
      let dg = abs(Int(pixels[lhsIndex + 1]) - Int(other.pixels[rhsIndex + 1]))
      let db = abs(Int(pixels[lhsIndex + 2]) - Int(other.pixels[rhsIndex + 2]))

      let lhsLuma =
        Int(pixels[lhsIndex]) * 299 +
        Int(pixels[lhsIndex + 1]) * 587 +
        Int(pixels[lhsIndex + 2]) * 114
      let rhsLuma =
        Int(other.pixels[rhsIndex]) * 299 +
        Int(other.pixels[rhsIndex + 1]) * 587 +
        Int(other.pixels[rhsIndex + 2]) * 114

      let colorAverage = Double(dr + dg + db) / 3.0
      let lumaDifference = Double(abs(lhsLuma - rhsLuma)) / 1000.0
      return colorAverage * 0.42 + lumaDifference * 0.58
    }
  }

  private struct ContentSlice {
    let raster: RasterImage
    let startRow: Int
    let rowCount: Int
  }

  private struct Match {
    let direction: ScrollingCaptureMergeDirection
    let deltaY: Int
    let pixelScore: Double
    let totalScore: Double
    let strongBandCount: Int
    let bandCount: Int
    let worstBandScore: Double
    let bandVariance: Double
    /// True when the frames themselves confirmed this offset across the whole
    /// overlap, rather than it merely scoring well.
    var confirmedByFrames = false
    /// True when the overlap was blank page and the offset is only the distance
    /// the scroll was asked to travel: the frames could not tell it apart from
    /// a page that did not move.
    var isBlankOverlap = false
  }

  private struct MatchSearchResult {
    let best: Match
    let runnerUp: Match?
  }

  private struct OverlapMetrics {
    let averageDifference: Double
    let strongBandCount: Int
    let bandCount: Int
    let worstDifference: Double
    let variance: Double
  }

  private struct VisionAlignmentEstimate {
    let deltaY: Int
    let agreementCount: Int
    let observedCount: Int
    let deltaSpread: Int
  }

  /// The offset verification for one frame pair, shared by every search of
  /// that pair. The plan depends only on the pair and the regions left out of
  /// it, and the sweeps of the guided and recovery searches ask about the same
  /// offsets again.
  private final class OffsetVerification {
    private let plan: ScrollingCaptureOffsetVerifier.Plan?
    private var verdicts: [ScrollingCaptureOffsetVerifier.Verdict?]

    init(plan: ScrollingCaptureOffsetVerifier.Plan?, maximumOffset: Int) {
      self.plan = plan
      verdicts = Array(repeating: nil, count: max(0, maximumOffset) + 1)
    }

    func verdict(_ offset: Int) -> ScrollingCaptureOffsetVerifier.Verdict {
      guard let plan else { return .noEvidence }
      guard verdicts.indices.contains(offset) else { return plan.verdict(offset: offset) }
      if let known = verdicts[offset] { return known }
      let verdict = plan.verdict(offset: offset)
      verdicts[offset] = verdict
      return verdict
    }
  }

  private var baseRaster: RasterImage?
  private var lastRaster: RasterImage?
  private var contentSlices: [ContentSlice] = []
  private var headerHeight = 0
  private var footerHeight = 0
  private var leadingStaticWidth = 0
  private var trailingStaticWidth = 0
  private var mergeDirection: ScrollingCaptureMergeDirection = .unresolved
  private var cachedMergedImage: CGImage?
  /// Committed slices already scaled to the preview width. Every commit
  /// redraws the preview, and rescaling the whole capture each time made a
  /// commit cost more the longer the capture grew.
  private var previewSliceCache: [CGImage?] = []
  private var previewSliceCacheWidth = 0
  private var lastMatch: Match?
  private var matchNotFoundCount = 0
  /// First row of `lastRaster` that belongs to the output but is not committed
  /// yet; the tail runs from here to the bottom of the content area. Pages fade
  /// or dim content near the bottom edge for as long as it sits there, so rows
  /// are only committed once a later frame has carried them `edgeClearance`
  /// rows clear of that edge. Until then they are rendered from the newest
  /// frame, along with the footer band below them.
  ///
  /// Anchored to its first row rather than stored as a count, so a footer
  /// estimate that grows mid-capture shortens the tail instead of shifting it.
  private var tailStartRow: Int?
  private var lastLuma: ScrollingCaptureLumaPlane?
  /// Votes on which rows are fixed chrome, gathered across frame pairs that
  /// moved.
  private var stickyVotes = ScrollingCaptureStickyEdgeAccumulator()
  /// Votes on which side columns stay put, cast column by column.
  private var sideVotes = ScrollingCaptureStickyEdgeAccumulator()
  /// Column-exact tracker used during final compositing so static sidebars
  /// never repeat down the output.
  private var exactSideTracker = ScrollingCaptureExactSideTracker()
  /// Rounds after which the chrome estimate is frozen for the capture.
  private static let settledStickyRounds = 8
  /// Rows of movement needed before a frame pair can vote on chrome.
  private static let minimumStickyMeasurementDelta = 8
  /// Shortest travel worth committing. Below this a step is indistinguishable
  /// from the jitter a page shows while it settles.
  private static let minimumConfirmedDelta = 18
  /// Rows appended in a row over blank page, where the frames cannot tell a
  /// scroll from a page that stopped. Bounded so a page that ends in white
  /// space, or a selection over a blank area, still reaches its end.
  private var consecutiveBlankRows = 0
  /// Deepest bottom-edge treatment measured on this page, in pixels.
  private var measuredDimmedDepth: Int?
  private var dimmingMeasurementCount = 0

  /// Pages that show no measurable treatment still keep a little lag, which
  /// absorbs a partly drawn row at the boundary.
  private static let minimumEdgeClearance = 80
  /// Added to the measured depth, since its last rows are the least certain.
  private static let edgeClearanceMargin = 60
  /// Rows of movement needed before a frame pair can say anything about the
  /// edge treatment.
  private static let minimumDimmingMeasurementDelta = 8
  /// Measurements after which the depth estimate is treated as settled.
  private static let maximumDimmingMeasurements = 8

  private(set) var acceptedFrameCount = 0

  /// The newest accepted frame, for diagnostics: the pair that failed to align
  /// is this frame and the one the commit brought in.
  func lastAcceptedImage() -> CGImage? {
    lastRaster?.makeCGImage()
  }

  var outputHeight: Int {
    renderedSlices.reduce(0) { $0 + $1.rowCount }
  }

  private var tailRowCount: Int {
    guard let tailStartRow, let lastRaster else { return 0 }
    return max(0, lastRaster.height - footerHeight - tailStartRow)
  }

  private var chromeHasSettled: Bool {
    stickyVotes.rounds >= Self.settledStickyRounds
  }

  private var sidesHaveSettled: Bool {
    sideVotes.rounds >= Self.settledStickyRounds
  }

  func start(with image: CGImage) -> ScrollingCaptureStitchUpdate? {
    guard let raster = RasterImage(cgImage: image) else { return nil }

    baseRaster = raster
    lastRaster = raster
    contentSlices = [ContentSlice(raster: raster, startRow: 0, rowCount: raster.height)]
    previewSliceCache.removeAll()
    headerHeight = 0
    footerHeight = 0
    leadingStaticWidth = 0
    trailingStaticWidth = 0
    mergeDirection = .unresolved
    cachedMergedImage = image
    lastMatch = nil
    matchNotFoundCount = 0
    tailStartRow = nil
    lastLuma = nil
    stickyVotes = ScrollingCaptureStickyEdgeAccumulator()
    sideVotes = ScrollingCaptureStickyEdgeAccumulator()
    exactSideTracker = ScrollingCaptureExactSideTracker()
    measuredDimmedDepth = nil
    dimmingMeasurementCount = 0
    consecutiveBlankRows = 0
    acceptedFrameCount = 1

    return ScrollingCaptureStitchUpdate(
      outcome: .initialized,
      mergedImage: image,
      acceptedFrameCount: acceptedFrameCount,
      outputHeight: outputHeight,
      matchFailureCount: matchNotFoundCount,
      mergeDirection: mergeDirection,
      likelyReachedBoundary: false,
      safety: .confirmed,
      alignmentDebug: ScrollingCaptureAlignmentDebugInfo(
        path: .initialFrame,
        usedVisionEstimate: false,
        confidence: 1,
        pixelScore: nil,
        totalScore: nil,
        appendDeltaY: nil,
        visionAgreementCount: 0
      )
    )
  }

  /// A coalesced commit may span several viewports. Prefer a single proven
  /// registration, then bisect the time interval until the missing links are
  /// found. Only a successful probe may advance the raster or chrome votes.
  /// The expensive general matcher runs at most once per batch.
  func appendBurst(
    _ images: [CGImage], maxOutputHeight: Int, expectedSignedDeltaPixels: Int?,
    renderMergedImage: Bool = false, settled: Bool = false
  ) -> (update: ScrollingCaptureStitchUpdate?, acceptedIndex: Int?) {
    guard let newest = images.last else { return (nil, nil) }
    let startHeight = outputHeight
    var accepted: Int?
    var latest: ScrollingCaptureStitchUpdate?
    var atLimit = false
    var newestStable = false
    func bridge(_ range: Range<Int>) {
      guard let end = range.last, !atLimit else { return }
      func probe() -> Bool {
        guard let update = append(
          images[end], maxOutputHeight: maxOutputHeight,
          renderMergedImage: false, landmarksOnly: true,
          sealSmallMotion: settled && end == images.count - 1
        ) else { return false }
        switch update.outcome {
        case .appended, .initialized, .reachedHeightLimit:
          accepted = end
          latest = update
          atLimit = update.outputHeight >= maxOutputHeight
          return true
        case .ignoredNoMovement:
          // A display refresh or disappearing scrollbar can arrive after
          // the last wheel event. It must not turn Done into a gap warning.
          if end == images.count - 1 {
            newestStable = true
            if latest == nil { latest = update }
          }
          return true
        case .ignoredAlignmentFailed: return false
        }
      }
      if probe() || range.count == 1 { return }
      let middle = range.lowerBound + range.count / 2
      let prior = accepted
      bridge(range.lowerBound..<middle)
      if !atLimit, accepted != prior, probe() { return }
      if middle < end {
        let before = accepted
        bridge(middle..<end)
        if !atLimit, accepted != before { _ = probe() }
      }
    }

    // When the input spans a viewport, a short repeated sentence many
    // screens away can look exactly like a valid join. Respect temporal
    // order, grouping only samples within about half a viewport of travel.
    let travel = abs(expectedSignedDeltaPixels ?? 0)
    if travel >= newest.height * 3 / 4 || (travel == 0 && images.count > 2) {
      let batchSize = travel == 0 ? 1 : max(1, newest.height * images.count / (2 * travel))
      for start in stride(from: 0, to: images.count, by: batchSize) {
        bridge(start..<min(images.count, start + batchSize))
        if atLimit { break }
      }
    } else {
      bridge(images.indices)
    }
    if !atLimit, !newestStable, accepted != images.count - 1 {
      let advanced = outputHeight - startHeight
      let remaining = expectedSignedDeltaPixels.flatMap { delta -> Int? in
        let magnitude = abs(delta) - advanced
        guard magnitude > 0 else { return nil }
        return delta < 0 ? -magnitude : magnitude
      }
      // A wheel estimate longer than the viewport cannot justify a short
      // repeat. Only the verified landmarks above may override that hint.
      if abs(remaining ?? 0) < newest.height {
        // Wheel events commonly stop before the pixels settle. Allow one
        // verified correlation search without inventing a travel estimate.
        let fallback = append(
          newest, maxOutputHeight: maxOutputHeight, expectedSignedDeltaPixels: remaining,
          renderMergedImage: false, sealSmallMotion: settled, manualRecovery: true
        )
        if let fallback {
          switch fallback.outcome {
          case .initialized, .appended, .reachedHeightLimit:
            accepted = images.count - 1
            latest = fallback
          case .ignoredNoMovement:
            newestStable = true
            if latest == nil { latest = fallback }
          case .ignoredAlignmentFailed:
            if latest == nil { latest = fallback }
          }
        }
      } else if latest == nil {
        matchNotFoundCount += 1
        latest = currentUpdate(outcome: .ignoredAlignmentFailed, includeMergedImage: false)
      }
    }
    if newestStable { matchNotFoundCount = 0 }
    if let latest, outputHeight > startHeight, startHeight > 0 {
      let outcome: ScrollingCaptureStitchOutcome = atLimit
        ? .reachedHeightLimit : .appended(deltaY: outputHeight - startHeight)
      var update = currentUpdate(outcome: outcome, includeMergedImage: renderMergedImage,
                                 alignmentDebug: latest.alignmentDebug)
      update.hasUnalignedTail = !atLimit && !newestStable && accepted != images.count - 1
      return (update, accepted)
    }
    return (latest, accepted)
  }

  func append(
    _ image: CGImage,
    maxOutputHeight: Int,
    expectedSignedDeltaPixels: Int? = nil,
    renderMergedImage: Bool = true,
    allowsSettledPartialStep: Bool = false,
    requiresExpectedTravel: Bool = false,
    landmarksOnly: Bool = false,
    sealSmallMotion: Bool = false,
    manualRecovery: Bool = false
  ) -> ScrollingCaptureStitchUpdate? {
    guard let lastRaster, let baseRaster else { return start(with: image) }
    guard let raster = RasterImage(cgImage: image) else { return nil }
    let expectedDeltaPixels = expectedSignedDeltaPixels.map(abs)
    guard raster.width == lastRaster.width, raster.height == lastRaster.height else {
      if landmarksOnly { return nil }
      matchNotFoundCount += 1
      return currentUpdate(outcome: .ignoredAlignmentFailed, includeMergedImage: renderMergedImage)
    }

    if raster.pixels == lastRaster.pixels, landmarksOnly || consecutiveBlankRows == 0 && expectedDeltaPixels == nil {
      return currentUpdate(outcome: .ignoredNoMovement, includeMergedImage: renderMergedImage,
                           likelyReachedBoundary: true)
    }
    let previousLuma = lastLuma ?? lastRaster.makeLumaPlane()
    self.lastLuma = previousLuma
    let currentLuma = raster.makeLumaPlane()
    // Until the votes settle, this pair's own estimate keeps chrome that has
    // not been voted in yet out of the matching region. Static side columns,
    // such as a window sidebar, never match at a real scroll offset and would
    // dilute every score. They are found first, because a sidebar stays put in
    // every row and would otherwise make ordinary rows look like chrome.
    let pairStaticSides = sidesHaveSettled
      ? ScrollingCaptureStaticSides.none
      : ScrollingCaptureStickyEdgeDetector.detectSides(
        previous: previousLuma,
        current: currentLuma,
        rowStart: headerHeight,
        rowEnd: raster.height - footerHeight
      )
    let inferredLeadingStaticWidth = max(leadingStaticWidth, pairStaticSides.leading)
    let inferredTrailingStaticWidth = max(trailingStaticWidth, pairStaticSides.trailing)
    let pairStickyEdges = chromeHasSettled
      ? ScrollingCaptureStickyEdges.none
      : ScrollingCaptureStickyEdgeDetector.detect(
        previous: previousLuma,
        current: currentLuma,
        columnStart: inferredLeadingStaticWidth,
        columnEnd: raster.width - inferredTrailingStaticWidth
      )
    let exact = landmarksOnly ? ScrollingCaptureOverlap.exact(
      previous: previousLuma, current: currentLuma,
      columns: 0..<max(1, raster.width - min(14, raster.width / 12)), minimum: 1
    ) : nil
    // Never crop away rows proven to move by the full-width comparison.
    let inferredHeaderHeight = min(max(headerHeight, pairStickyEdges.top), exact?.top ?? raster.height)
    let inferredFooterHeight = min(max(footerHeight, pairStickyEdges.bottom), exact?.bottom ?? raster.height)

    let frameDifference = contentDifference(
      previous: lastRaster,
      current: raster,
      headerHeight: inferredHeaderHeight,
      footerHeight: inferredFooterHeight,
      leadingStaticWidth: inferredLeadingStaticWidth,
      trailingStaticWidth: inferredTrailingStaticWidth
    )

    let contentColumns = matchingColumnBounds(
      width: raster.width,
      leadingStaticWidth: inferredLeadingStaticWidth,
      trailingStaticWidth: inferredTrailingStaticWidth
    )
    let contentHeight = raster.height - inferredHeaderHeight - inferredFooterHeight

    var alignmentPath: ScrollingCaptureAlignmentPath = .fastGuided
    var match: Match?
    var visionAlignmentEstimate: VisionAlignmentEstimate?

    if landmarksOnly, contentHeight >= 48,
       let (start, end) = contentColumns,
       let delta = exact?.delta ?? ScrollingCaptureOverlap.displacement(
         previous: previousLuma, current: currentLuma,
         rows: inferredHeaderHeight..<(raster.height - inferredFooterHeight),
         columns: start..<end, allowRebound: mergeDirection == .appendFromBottom
       ) {
      if delta <= 0 {
        return currentUpdate(outcome: .ignoredNoMovement, includeMergedImage: false,
                             likelyReachedBoundary: true)
      }
      guard let metrics = overlapMetrics(
         previous: lastRaster, current: raster, direction: .appendFromBottom, deltaY: delta,
         headerHeight: inferredHeaderHeight, footerHeight: inferredFooterHeight,
         leadingStaticWidth: inferredLeadingStaticWidth, trailingStaticWidth: inferredTrailingStaticWidth
       ) else { return nil }
      alignmentPath = .landmarks
      match = Match(
        direction: .appendFromBottom, deltaY: delta, pixelScore: metrics.averageDifference,
        totalScore: metrics.averageDifference, strongBandCount: metrics.strongBandCount,
        bandCount: metrics.bandCount, worstBandScore: metrics.worstDifference,
        bandVariance: metrics.variance, confirmedByFrames: true
      )
    }
    if landmarksOnly {
      if let match, match.deltaY < Self.minimumConfirmedDelta, !sealSmallMotion {
        // Accumulate sub-threshold steps without changing the anchor.
        return currentUpdate(outcome: .ignoredNoMovement, includeMergedImage: false)
      }
      if match == nil {
        guard frameDifference < 1.0 else { return nil }
        return currentUpdate(outcome: .ignoredNoMovement, includeMergedImage: false,
                             likelyReachedBoundary: true)
      }
    }

    // General matcher: Multi-strip FFT ZNCC global search + dense full-overlap verification.
    // Finds the true offset across repeating card grids without relying on noisy CGEvent deltas.
    if match == nil, (mergeDirection == .unresolved || mergeDirection == .appendFromBottom),
       let (colStart, colEnd) = contentColumns,
       contentHeight >= 64 {
      let minDelta = sealSmallMotion ? 1
        : max(12, min(Self.minimumConfirmedDelta, (expectedDeltaPixels ?? Self.minimumConfirmedDelta) / 2))
      let maxDelta = max(minDelta, contentHeight - max(48, Int(Double(contentHeight) * 0.12)))
      if minDelta <= maxDelta,
         let global = ScrollingCaptureGlobalMatcher.findBestDownwardOffset(
           previous: previousLuma,
           current: currentLuma,
           headerHeight: inferredHeaderHeight,
           footerHeight: inferredFooterHeight,
           columnStart: colStart,
           columnEnd: colEnd,
           minDelta: minDelta,
           maxDelta: maxDelta,
           extraCandidates: [expectedDeltaPixels, lastMatch?.deltaY].compactMap { $0 }
         ),
         global.isUniqueLock,
         global.deltaY >= (sealSmallMotion ? 1 : Self.minimumConfirmedDelta) {
        let globalPassesTravel: Bool = {
          if manualRecovery && expectedDeltaPixels == nil {
            guard (global.runnerUpNCC ?? 0) < 0.90 else { return false }
            return ScrollingCaptureOverlap.verified(
              previous: previousLuma, current: currentLuma, delta: global.deltaY,
              rows: inferredHeaderHeight..<(raster.height - inferredFooterHeight),
              columns: colStart..<colEnd
            )
          }
          if requiresExpectedTravel {
            return fitsAnyExpectation(global.deltaY, expectations: [expectedDeltaPixels].compactMap { $0 })
          }
          if let expectedDeltaPixels, expectedDeltaPixels > 0, global.deltaY > expectedDeltaPixels * 2 {
            let exceedsViewportLeapCap = global.deltaY > Int(Double(contentHeight) * 0.58)
            let hasPeriodicCompetingPeak = (global.runnerUpNCC ?? 0) >= 0.55
            if exceedsViewportLeapCap || hasPeriodicCompetingPeak {
              return false
            }
          }
          return true
        }()

        if globalPassesTravel,
           let metrics = overlapMetrics(
             previous: lastRaster,
             current: raster,
             direction: .appendFromBottom,
             deltaY: global.deltaY,
             headerHeight: inferredHeaderHeight,
             footerHeight: inferredFooterHeight,
             leadingStaticWidth: inferredLeadingStaticWidth,
             trailingStaticWidth: inferredTrailingStaticWidth
           ) {
          match = Match(
            direction: .appendFromBottom,
            deltaY: global.deltaY,
            pixelScore: metrics.averageDifference,
            totalScore: metrics.averageDifference,
            strongBandCount: metrics.strongBandCount,
            bandCount: metrics.bandCount,
            worstBandScore: metrics.worstDifference,
            bandVariance: metrics.variance,
            confirmedByFrames: true
          )
          alignmentPath = .globalFFT
        }
      }
    }

    if match == nil, !(manualRecovery && expectedDeltaPixels == nil) {
      let verification = makeOffsetVerification(
        previousLuma: previousLuma,
        currentLuma: currentLuma,
        headerHeight: inferredHeaderHeight,
        footerHeight: inferredFooterHeight,
        leadingStaticWidth: inferredLeadingStaticWidth,
        trailingStaticWidth: inferredTrailingStaticWidth
      )
      visionAlignmentEstimate = estimateVisionAlignment(
        previous: lastRaster,
        current: raster,
        headerHeight: inferredHeaderHeight,
        footerHeight: inferredFooterHeight,
        leadingStaticWidth: inferredLeadingStaticWidth,
        trailingStaticWidth: inferredTrailingStaticWidth
      )
      // A wheel request is an upper bound at the end of a scroll area. Only a
      // viewport independently verified as settled may use a smaller visual prior.
      let matchingExpectedDelta: Int?
      if allowsSettledPartialStep,
         let expectedDeltaPixels,
         let estimate = visionAlignmentEstimate,
         estimate.agreementCount >= 2,
         estimate.deltaY > 0, estimate.deltaY < expectedDeltaPixels {
        matchingExpectedDelta = estimate.deltaY * ((expectedSignedDeltaPixels ?? 0) < 0 ? -1 : 1)
      } else {
        matchingExpectedDelta = expectedSignedDeltaPixels
      }
      let fastGuidedMatch = bestMatch(
        previous: lastRaster,
        current: raster,
        verification: verification,
        requiresExpectedTravel: requiresExpectedTravel,
        headerHeight: inferredHeaderHeight,
        footerHeight: inferredFooterHeight,
        leadingStaticWidth: inferredLeadingStaticWidth,
        trailingStaticWidth: inferredTrailingStaticWidth,
        expectedSignedDeltaPixels: matchingExpectedDelta,
        requestedDeltaPixels: expectedDeltaPixels,
        visionAlignmentEstimate: nil,
        searchMode: .guided
      )
      let strongVisionMovement = hasStrongVisionMovement(visionAlignmentEstimate)

      if
        frameDifference < 8.5,
        !strongVisionMovement,
        fastGuidedMatch == nil
      {
        return currentUpdate(
          outcome: .ignoredNoMovement,
          includeMergedImage: renderMergedImage,
          likelyReachedBoundary: true,
          alignmentDebug: ScrollingCaptureAlignmentDebugInfo(
            path: .duplicateBoundary,
            usedVisionEstimate: visionAlignmentEstimate != nil,
            confidence: 1,
            pixelScore: nil,
            totalScore: nil,
            appendDeltaY: nil,
            visionAgreementCount: 0
          )
        )
      }

      match = fastGuidedMatch

      if shouldValidateFastGuidedMatch(match, visionAlignmentEstimate: visionAlignmentEstimate) {
        let guidedVisionMatch = bestMatch(
          previous: lastRaster,
          current: raster,
          verification: verification,
          requiresExpectedTravel: requiresExpectedTravel,
          headerHeight: inferredHeaderHeight,
          footerHeight: inferredFooterHeight,
          leadingStaticWidth: inferredLeadingStaticWidth,
          trailingStaticWidth: inferredTrailingStaticWidth,
          expectedSignedDeltaPixels: matchingExpectedDelta,
          requestedDeltaPixels: expectedDeltaPixels,
          visionAlignmentEstimate: visionAlignmentEstimate,
          searchMode: .guided
        )

        if let guidedVisionMatch {
          match = guidedVisionMatch
          alignmentPath = .guidedVision
        } else if match == nil || !fastGuidedMatchDisagreesWithVision(match, visionAlignmentEstimate: visionAlignmentEstimate) {
          match = fastGuidedMatch
          alignmentPath = .fastGuided
        } else {
          match = nil
        }
      }

      if match == nil {
        match = bestMatch(
          previous: lastRaster,
          current: raster,
          verification: verification,
          requiresExpectedTravel: requiresExpectedTravel,
          headerHeight: inferredHeaderHeight,
          footerHeight: inferredFooterHeight,
          leadingStaticWidth: inferredLeadingStaticWidth,
          trailingStaticWidth: inferredTrailingStaticWidth,
          expectedSignedDeltaPixels: matchingExpectedDelta,
          requestedDeltaPixels: expectedDeltaPixels,
          visionAlignmentEstimate: visionAlignmentEstimate,
          searchMode: .recovery
        )
        alignmentPath = .recoveryVision
      }

      if
        let expectedDeltaPixels,
        expectedDeltaPixels > 0,
        let candidate = match,
        // The frames confirmed this offset across the whole overlap, which beats
        // any expectation about how far the page should have travelled: a page
        // often moves less than it was asked to, and a short move that the frames
        // confirm is real content, not a mid-scroll frame.
        !candidate.confirmedByFrames,
        !isVerifiedSettledPartialMatch(candidate, expectedDeltaPixels: expectedDeltaPixels,
          visionAlignmentEstimate: visionAlignmentEstimate, allowed: allowsSettledPartialStep),
        stronglyContradictsKnownStep(
          candidate,
          expectedDeltaPixels: expectedDeltaPixels,
          visionAlignmentEstimate: visionAlignmentEstimate
        )
      {
        matchNotFoundCount += 1
        return currentUpdate(
          outcome: .ignoredAlignmentFailed,
          includeMergedImage: renderMergedImage,
          alignmentDebug: ScrollingCaptureAlignmentDebugInfo(
            path: .alignmentFailed,
            usedVisionEstimate: visionAlignmentEstimate != nil,
            confidence: matcherConfidence(for: candidate),
            pixelScore: candidate.pixelScore,
            totalScore: candidate.totalScore,
            appendDeltaY: candidate.deltaY,
            visionAgreementCount: visionAlignmentEstimate?.agreementCount ?? 0
          )
        )
      }

      if isLikelyDuplicateBoundary(
        frameDifference: frameDifference,
        match: match,
        expectedDeltaPixels: expectedDeltaPixels,
        visionAlignmentEstimate: visionAlignmentEstimate
      ) {
        return currentUpdate(
          outcome: .ignoredNoMovement,
          includeMergedImage: renderMergedImage,
          likelyReachedBoundary: true,
          alignmentDebug: ScrollingCaptureAlignmentDebugInfo(
            path: .duplicateBoundary,
            usedVisionEstimate: visionAlignmentEstimate != nil,
            confidence: match.map { matcherConfidence(for: $0) } ?? 1,
            pixelScore: match?.pixelScore,
            totalScore: match?.totalScore,
            appendDeltaY: nil,
            visionAgreementCount: visionAlignmentEstimate?.agreementCount ?? 0
          )
        )
      }
    }

    guard let match else {
      matchNotFoundCount += 1
      return currentUpdate(
        outcome: .ignoredAlignmentFailed,
        includeMergedImage: renderMergedImage,
        alignmentDebug: ScrollingCaptureAlignmentDebugInfo(
          path: .alignmentFailed,
          usedVisionEstimate: visionAlignmentEstimate != nil,
          confidence: 0,
          pixelScore: nil,
          totalScore: nil,
          appendDeltaY: nil,
          visionAgreementCount: visionAlignmentEstimate?.agreementCount ?? 0
        )
      )
    }

    // Blank page scrolling past and blank page standing still look the same.
    // Crossing up to one viewport of it keeps a capture moving over a gap
    // between sections; past that it is treated as the end, or a page that
    // ends in white space would be extended with blank rows until the height
    // limit, and Auto Scroll would never see the end.
    if match.isBlankOverlap,
       consecutiveBlankRows + match.deltaY > blankCrossingLimit(frameHeight: raster.height) {
      return currentUpdate(
        outcome: .ignoredNoMovement,
        includeMergedImage: renderMergedImage,
        likelyReachedBoundary: true,
        alignmentDebug: ScrollingCaptureAlignmentDebugInfo(
          path: .duplicateBoundary,
          usedVisionEstimate: visionAlignmentEstimate != nil,
          confidence: matcherConfidence(for: match),
          pixelScore: match.pixelScore,
          totalScore: match.totalScore,
          appendDeltaY: nil,
          visionAgreementCount: visionAlignmentEstimate?.agreementCount ?? 0
        )
      )
    }

    var votedStickyEdges = voteOnStickyEdgesIfNeeded(
      previous: previousLuma,
      current: currentLuma,
      deltaY: match.deltaY,
      columnStart: inferredLeadingStaticWidth,
      columnEnd: raster.width - inferredTrailingStaticWidth
    )

    if let exact {
      votedStickyEdges.top = min(votedStickyEdges.top, exact.top)
      votedStickyEdges.bottom = min(votedStickyEdges.bottom, exact.bottom)
    }
    measureEdgeDimmingIfNeeded(
      previous: previousLuma,
      current: currentLuma,
      deltaY: match.deltaY,
      headerHeight: max(inferredHeaderHeight, votedStickyEdges.top),
      footerHeight: max(inferredFooterHeight, votedStickyEdges.bottom),
      leadingStaticWidth: inferredLeadingStaticWidth,
      trailingStaticWidth: inferredTrailingStaticWidth
    )

    // Side columns steer matching and exactSideTracker tracks the exact static
    // sidebar width for final output compositing.
    let effectiveRowStart = max(inferredHeaderHeight, votedStickyEdges.top)
    let effectiveRowEnd = raster.height - max(inferredFooterHeight, votedStickyEdges.bottom)
    let votedStaticSides = voteOnStaticSidesIfNeeded(
      previous: previousLuma,
      current: currentLuma,
      deltaY: match.deltaY,
      rowStart: effectiveRowStart,
      rowEnd: effectiveRowEnd
    )
    exactSideTracker.observe(
      previous: previousLuma,
      current: currentLuma,
      rowStart: effectiveRowStart,
      rowEnd: effectiveRowEnd
    )

    if mergeDirection == .unresolved {
      mergeDirection = match.direction
      headerHeight = max(inferredHeaderHeight, votedStickyEdges.top)
      footerHeight = max(inferredFooterHeight, votedStickyEdges.bottom)
      leadingStaticWidth = max(inferredLeadingStaticWidth, votedStaticSides.leading)
      trailingStaticWidth = max(inferredTrailingStaticWidth, votedStaticSides.trailing)
      bootstrapContentSlices(with: baseRaster)
    } else {
      // Chrome only grows, and stops changing once the votes settle: any strip
      // cut with a band too short repeats that chrome down the capture.
      headerHeight = max(headerHeight, votedStickyEdges.top)
      // The footer must never jump past the first uncommitted row.
      // That would count already emitted rows a second time.
      let availableTail = raster.height - (tailStartRow ?? 0)
      footerHeight = min(availableTail, max(footerHeight, votedStickyEdges.bottom))
      leadingStaticWidth = max(leadingStaticWidth, votedStaticSides.leading)
      trailingStaticWidth = max(trailingStaticWidth, votedStaticSides.trailing)
    }

    let remainingHeight = maxOutputHeight - outputHeight
    guard remainingHeight > 0 else {
      return currentUpdate(
        outcome: .reachedHeightLimit,
        includeMergedImage: renderMergedImage,
        alignmentDebug: makeAlignmentDebugInfo(
          for: match,
          path: .heightLimit,
          usedVisionEstimate: visionAlignmentEstimate != nil,
          visionAlignmentEstimate: visionAlignmentEstimate
        )
      )
    }

    let acceptedDelta = min(match.deltaY, remainingHeight)
    guard sliceStartRow(for: match.direction, in: raster, deltaY: match.deltaY) != nil else {
      matchNotFoundCount += 1
      return currentUpdate(
        outcome: .ignoredAlignmentFailed,
        includeMergedImage: renderMergedImage,
        alignmentDebug: ScrollingCaptureAlignmentDebugInfo(
          path: .alignmentFailed,
          usedVisionEstimate: visionAlignmentEstimate != nil,
          confidence: 0,
          pixelScore: match.pixelScore,
          totalScore: match.totalScore,
          appendDeltaY: nil,
          visionAgreementCount: visionAlignmentEstimate?.agreementCount ?? 0
        )
      )
    }

    advanceTail(
      from: lastRaster,
      to: raster,
      previousLuma: previousLuma, currentLuma: currentLuma,
      deltaY: match.deltaY,
      acceptedDelta: acceptedDelta,
      effectiveHeaderHeight: max(headerHeight, inferredHeaderHeight),
      effectiveFooterHeight: max(footerHeight, inferredFooterHeight)
    )
    self.lastRaster = raster
    self.lastLuma = currentLuma
    self.lastMatch = Match(
      direction: match.direction,
      deltaY: acceptedDelta,
      pixelScore: match.pixelScore,
      totalScore: match.totalScore,
      strongBandCount: match.strongBandCount,
      bandCount: match.bandCount,
      worstBandScore: match.worstBandScore,
      bandVariance: match.bandVariance
    )
    self.matchNotFoundCount = 0
    consecutiveBlankRows = match.isBlankOverlap ? consecutiveBlankRows + acceptedDelta : 0
    acceptedFrameCount += 1
    cachedMergedImage = nil

    let outcome: ScrollingCaptureStitchOutcome = acceptedDelta < match.deltaY
      ? .reachedHeightLimit
      : .appended(deltaY: acceptedDelta)

    return currentUpdate(
      outcome: outcome,
      includeMergedImage: renderMergedImage,
      alignmentDebug: makeAlignmentDebugInfo(
        for: match,
        path: acceptedDelta < match.deltaY ? .heightLimit : alignmentPath,
        usedVisionEstimate: visionAlignmentEstimate != nil,
        visionAlignmentEstimate: visionAlignmentEstimate,
        appendDeltaY: acceptedDelta
      )
    )
  }

  func mergedImage() -> CGImage? {
    if let cachedMergedImage {
      return cachedMergedImage
    }

    guard let baseRaster else { return nil }
    let width = baseRaster.width
    let bytesPerRow = baseRaster.bytesPerRow
    let height = outputHeight
    guard height > 0 else { return nil }

    var mergedPixels = [UInt8](repeating: 0, count: height * bytesPerRow)
    var destinationRow = 0

    for slice in renderedSlices {
      slice.raster.copyRows(
        startRow: slice.startRow,
        rowCount: slice.rowCount,
        into: &mergedPixels,
        destinationRow: destinationRow
      )
      destinationRow += slice.rowCount
    }

    compositeStaticSidebars(
      into: &mergedPixels,
      baseRaster: baseRaster,
      lastRaster: lastRaster ?? baseRaster,
      outputHeight: height
    )

    cachedMergedImage = RasterImage.makeCGImage(
      width: width,
      height: height,
      bytesPerRow: bytesPerRow,
      pixels: mergedPixels
    )
    return cachedMergedImage
  }

  func previewImage(maxPixelWidth: Int, maxPixelHeight: Int) -> CGImage? {
    guard let baseRaster else { return nil }
    let documentHeight = max(outputHeight, 1)
    let safeMaxPixelWidth = max(1, maxPixelWidth)
    let safeMaxPixelHeight = max(1, maxPixelHeight)
    let targetScale = min(
      1,
      Double(safeMaxPixelWidth) / Double(baseRaster.width),
      Double(safeMaxPixelHeight) / Double(documentHeight)
    )

    let targetWidth = max(1, Int((Double(baseRaster.width) * targetScale).rounded()))
    let targetHeight = max(1, Int((Double(documentHeight) * targetScale).rounded()))
    let bytesPerRow = targetWidth * 4
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

    guard
      let context = CGContext(
        data: nil,
        width: targetWidth,
        height: targetHeight,
        bitsPerComponent: 8,
        bytesPerRow: bytesPerRow,
        space: colorSpace,
        bitmapInfo: bitmapInfo
      )
    else {
      return nil
    }

    context.interpolationQuality = .medium

    if let cachedMergedImage {
      context.draw(cachedMergedImage, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
      return context.makeImage()
    }

    let cacheWidth = max(1, min(safeMaxPixelWidth, baseRaster.width))
    if cacheWidth != previewSliceCacheWidth {
      previewSliceCache.removeAll()
      previewSliceCacheWidth = cacheWidth
    }
    var destinationRow = 0
    for (index, slice) in renderedSlices.enumerated() {
      let sliceImage: CGImage?
      if index < contentSlices.count {
        if index >= previewSliceCache.count {
          previewSliceCache.append(contentsOf: Array(repeating: nil, count: index - previewSliceCache.count + 1))
        }
        if previewSliceCache[index] == nil {
          previewSliceCache[index] = makeScaledSliceImage(slice, width: cacheWidth)
        }
        sliceImage = previewSliceCache[index]
      } else {
        // The tail and footer are redrawn from the newest frame on every commit.
        sliceImage = makeScaledSliceImage(slice, width: cacheWidth)
      }
      guard let sliceImage else {
        destinationRow += slice.rowCount
        continue
      }

      let sourceTop = CGFloat(destinationRow) / CGFloat(documentHeight)
      let sourceBottom = CGFloat(destinationRow + slice.rowCount) / CGFloat(documentHeight)
      let destinationTop = (CGFloat(targetHeight) * (1 - sourceTop)).rounded()
      let destinationBottom = (CGFloat(targetHeight) * (1 - sourceBottom)).rounded()
      let destinationRect = CGRect(
        x: 0,
        y: destinationBottom,
        width: CGFloat(targetWidth),
        height: destinationTop - destinationBottom
      )
      if !destinationRect.isEmpty { context.draw(sliceImage, in: destinationRect) }
      destinationRow += slice.rowCount
    }

    // 侧边栏直接按目标缩略尺寸在轻量 CGContext 内覆绘，避免每帧分配数百 MB 的全尺寸 mergedImage。
    if outputHeight > baseRaster.height {
      let last = lastRaster ?? baseRaster
      let leading = exactSideTracker.exactLeadingWidth
      let trailing = exactSideTracker.exactTrailingWidth
      if leading > 0 {
        drawPreviewStaticSidebarBand(
          in: context,
          baseRaster: baseRaster,
          lastRaster: last,
          xStart: 0,
          xEnd: leading,
          targetWidth: targetWidth,
          targetHeight: targetHeight
        )
      }
      if trailing > 0 {
        drawPreviewStaticSidebarBand(
          in: context,
          baseRaster: baseRaster,
          lastRaster: last,
          xStart: max(0, baseRaster.width - trailing),
          xEnd: baseRaster.width,
          targetWidth: targetWidth,
          targetHeight: targetHeight
        )
      }
    }

    return context.makeImage()
  }

  private func makeScaledSliceImage(_ slice: ContentSlice, width: Int) -> CGImage? {
    guard
      let fullImage = slice.raster.makeCroppedCGImage(
        xStart: 0,
        xEnd: slice.raster.width,
        startRow: slice.startRow,
        rowCount: slice.rowCount
      )
    else { return nil }
    guard width < fullImage.width else { return fullImage }
    let height = max(1, Int((Double(slice.rowCount) * Double(width) / Double(fullImage.width)).rounded()))
    guard
      let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
      )
    else { return fullImage }
    context.interpolationQuality = .medium
    context.draw(fullImage, in: CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage() ?? fullImage
  }

  private func drawPreviewStaticSidebarBand(
    in context: CGContext,
    baseRaster: RasterImage,
    lastRaster: RasterImage,
    xStart: Int,
    xEnd: Int,
    targetWidth: Int,
    targetHeight: Int
  ) {
    guard xEnd > xStart, baseRaster.width > 0, outputHeight > 0 else { return }
    let xMinFrac = CGFloat(xStart) / CGFloat(baseRaster.width)
    let xMaxFrac = CGFloat(xEnd) / CGFloat(baseRaster.width)
    let dstX = CGFloat(targetWidth) * xMinFrac
    let dstW = max(1, CGFloat(targetWidth) * (xMaxFrac - xMinFrac))

    let topRows = max(0, min(baseRaster.height - footerHeight, outputHeight))
    let bottomRows = max(0, min(footerHeight, lastRaster.height))

    // 中间延伸纯色背景填充
    let ySample = min(max(headerHeight, 0), max(0, baseRaster.height - 1))
    let xSample = min(max(xStart + (xEnd - xStart) / 2, 0), max(0, baseRaster.width - 1))
    let sampleIdx = ySample * baseRaster.bytesPerRow + xSample * 4
    if sampleIdx + 3 < baseRaster.pixels.count {
      let r = CGFloat(baseRaster.pixels[sampleIdx]) / 255.0
      let g = CGFloat(baseRaster.pixels[sampleIdx + 1]) / 255.0
      let b = CGFloat(baseRaster.pixels[sampleIdx + 2]) / 255.0
      let a = CGFloat(baseRaster.pixels[sampleIdx + 3]) / 255.0
      context.setFillColor(red: r, green: g, blue: b, alpha: a)
      context.fill(CGRect(x: dstX, y: 0, width: dstW, height: CGFloat(targetHeight)))
    }

    if topRows > 0,
       let topImage = baseRaster.makeCroppedCGImage(xStart: xStart, xEnd: xEnd, startRow: 0, rowCount: topRows) {
      let topBottomFrac = CGFloat(topRows) / CGFloat(outputHeight)
      let dstY = CGFloat(targetHeight) * (1 - topBottomFrac)
      let dstH = max(1, CGFloat(targetHeight) - dstY)
      context.draw(topImage, in: CGRect(x: dstX, y: dstY, width: dstW, height: dstH))
    }

    if bottomRows > 0,
       let bottomImage = lastRaster.makeCroppedCGImage(
         xStart: xStart,
         xEnd: xEnd,
         startRow: lastRaster.height - bottomRows,
         rowCount: bottomRows
       ) {
      let bottomH = max(1, CGFloat(targetHeight) * (CGFloat(bottomRows) / CGFloat(outputHeight)))
      context.draw(bottomImage, in: CGRect(x: dstX, y: 0, width: dstW, height: bottomH))
    }
  }

  private func currentUpdate(
    outcome: ScrollingCaptureStitchOutcome,
    includeMergedImage: Bool = true,
    likelyReachedBoundary: Bool = false,
    safety: ScrollingCaptureStitchSafety? = nil,
    alignmentDebug: ScrollingCaptureAlignmentDebugInfo? = nil
  ) -> ScrollingCaptureStitchUpdate {
    ScrollingCaptureStitchUpdate(
      outcome: outcome,
      mergedImage: includeMergedImage ? mergedImage() : cachedMergedImage,
      acceptedFrameCount: acceptedFrameCount,
      outputHeight: outputHeight,
      matchFailureCount: matchNotFoundCount,
      mergeDirection: mergeDirection,
      likelyReachedBoundary: likelyReachedBoundary,
      safety: safety ?? defaultSafety(for: outcome),
      alignmentDebug: alignmentDebug,
      hasUnalignedTail: defaultSafety(for: outcome).isUnsafe
    )
  }

  private func defaultSafety(for outcome: ScrollingCaptureStitchOutcome) -> ScrollingCaptureStitchSafety {
    switch outcome {
    case .initialized, .appended, .ignoredNoMovement, .reachedHeightLimit:
      return .confirmed
    case .ignoredAlignmentFailed:
      return .unsafe(reason: "alignment-failed")
    }
  }

  private func makeAlignmentDebugInfo(
    for match: Match,
    path: ScrollingCaptureAlignmentPath,
    usedVisionEstimate: Bool,
    visionAlignmentEstimate: VisionAlignmentEstimate?,
    appendDeltaY: Int? = nil
  ) -> ScrollingCaptureAlignmentDebugInfo {
    ScrollingCaptureAlignmentDebugInfo(
      path: path,
      usedVisionEstimate: usedVisionEstimate,
      confidence: matcherConfidence(for: match),
      pixelScore: match.pixelScore,
      totalScore: match.totalScore,
      appendDeltaY: appendDeltaY,
      visionAgreementCount: visionAlignmentEstimate?.agreementCount ?? 0
    )
  }

  /// The base frame keeps its header, which is genuine content the first time
  /// it is seen. Its own bottom rows are edge-treated like any other frame's,
  /// so they stay in the tail until a later frame carries them clear.
  private func bootstrapContentSlices(with baseRaster: RasterImage) {
    let contentBottom = baseRaster.height - footerHeight
    let contentHeight = max(1, contentBottom - headerHeight)
    let tailStart = contentBottom - min(edgeClearance, contentHeight - 1)
    tailStartRow = tailStart
    contentSlices = [ContentSlice(raster: baseRaster, startRow: 0, rowCount: tailStart)]
    previewSliceCache.removeAll()
  }

  /// Committed slices, then the uncommitted tail and the footer band, both
  /// drawn from the newest accepted frame. Fixed chrome along the bottom is
  /// kept out of every strip, so it appears once, at the end, in the state the
  /// capture finished in.
  private var renderedSlices: [ContentSlice] {
    guard mergeDirection != .unresolved, let lastRaster else { return contentSlices }
    let contentBottom = lastRaster.height - footerHeight
    var slices = contentSlices
    if tailRowCount > 0 {
      slices.append(
        ContentSlice(raster: lastRaster, startRow: contentBottom - tailRowCount, rowCount: tailRowCount)
      )
    }
    if footerHeight > 0 {
      slices.append(ContentSlice(raster: lastRaster, startRow: contentBottom, rowCount: footerHeight))
    }
    return slices
  }

  /// Votes with frame pairs that really moved until the estimate settles.
  /// - Returns: the chrome the votes support so far.
  private func voteOnStickyEdgesIfNeeded(
    previous: ScrollingCaptureLumaPlane,
    current: ScrollingCaptureLumaPlane,
    deltaY: Int,
    columnStart: Int,
    columnEnd: Int
  ) -> ScrollingCaptureStickyEdges {
    if !chromeHasSettled, deltaY >= Self.minimumStickyMeasurementDelta {
      stickyVotes.add(
        ScrollingCaptureStickyEdgeDetector.chromeRows(
          previous: previous,
          current: current,
          columnStart: columnStart,
          columnEnd: columnEnd
        )
      )
    }
    return stickyVotes.edges(frameHeight: current.height)
  }

  private func voteOnStaticSidesIfNeeded(
    previous: ScrollingCaptureLumaPlane,
    current: ScrollingCaptureLumaPlane,
    deltaY: Int,
    rowStart: Int,
    rowEnd: Int
  ) -> ScrollingCaptureStaticSides {
    if !sidesHaveSettled, deltaY >= Self.minimumStickyMeasurementDelta {
      sideVotes.add(
        ScrollingCaptureStickyEdgeDetector.staticColumns(
          previous: previous,
          current: current,
          rowStart: rowStart,
          rowEnd: rowEnd
        )
      )
    }
    return sideVotes.sides(frameWidth: current.width)
  }

  /// Blank rows that may be appended in a row: one viewport of content area.
  private func blankCrossingLimit(frameHeight: Int) -> Int {
    max(1, frameHeight - headerHeight - footerHeight)
  }

  /// Rows the tail must be carried clear of the bottom edge before it is
  /// committed. Capped so it never holds back more than a third of the frame.
  private var edgeClearance: Int {
    guard let baseRaster else { return 0 }
    let usableHeight = baseRaster.height - headerHeight - footerHeight
    guard usableHeight > 0 else { return 0 }
    let measured = (measuredDimmedDepth ?? 0) + Self.edgeClearanceMargin
    return min(max(Self.minimumEdgeClearance, measured), usableHeight / 3)
  }

  /// Rows above the bottom of the content area that say nothing about an
  /// offset, because the page draws them differently there.
  ///
  /// A page that fades its content out towards a pinned footer redraws the
  /// same rows paler as they approach the edge, so the correct offset still
  /// leaves them disagreeing. On a Gemini conversation those rows outnumbered
  /// the ones that agreed, and the true step was voted down at 48% of the
  /// rows — just under the bar — while no other offset came close.
  private func verificationFooter(footerHeight: Int, headerHeight: Int, frameHeight: Int) -> Int {
    guard let measuredDimmedDepth, measuredDimmedDepth > 0 else { return footerHeight }
    let usableHeight = frameHeight - headerHeight - footerHeight
    guard usableHeight > 0 else { return footerHeight }
    return footerHeight + min(measuredDimmedDepth, usableHeight / 3)
  }

  /// Measured on the first few frame pairs that really moved, then frozen. The
  /// depth only ever grows, since a band that reaches further on one pair
  /// reaches that far.
  private func measureEdgeDimmingIfNeeded(
    previous: ScrollingCaptureLumaPlane,
    current: ScrollingCaptureLumaPlane,
    deltaY: Int,
    headerHeight: Int,
    footerHeight: Int,
    leadingStaticWidth: Int,
    trailingStaticWidth: Int
  ) {
    guard
      dimmingMeasurementCount < Self.maximumDimmingMeasurements,
      deltaY >= Self.minimumDimmingMeasurementDelta
    else { return }

    let columns = matchingColumnBounds(
      width: previous.width,
      leadingStaticWidth: leadingStaticWidth,
      trailingStaticWidth: trailingStaticWidth
    )
    guard
      let depth = ScrollingCaptureEdgeDimmingDetector.dimmedDepth(
        previous: previous,
        current: current,
        offset: deltaY,
        headerHeight: headerHeight,
        footerHeight: footerHeight,
        xStart: columns?.0 ?? 0,
        xEnd: columns?.1
      )
    else { return }

    dimmingMeasurementCount += 1
    measuredDimmedDepth = max(measuredDimmedDepth ?? 0, depth)
  }

  /// Moves the uncommitted tail from `previous` into `current`, which shows the
  /// content `deltaY` rows higher, and commits every tail row that now sits at
  /// least `edgeClearance` rows above the bottom edge.
  private func advanceTail(
    from previous: RasterImage,
    to current: RasterImage,
    previousLuma: ScrollingCaptureLumaPlane, currentLuma: ScrollingCaptureLumaPlane,
    deltaY: Int,
    acceptedDelta: Int,
    effectiveHeaderHeight: Int,
    effectiveFooterHeight: Int
  ) {
    let previousContentBottom = previous.height - footerHeight
    let contentBottom = current.height - footerHeight
    var tailStart = min(tailStartRow ?? previousContentBottom, previousContentBottom)

    // Tail rows that scroll under the header in `current` can only come from
    // `previous`.
    let hiddenEnd = min(max(headerHeight, effectiveHeaderHeight) + deltaY, previousContentBottom)
    if hiddenEnd > tailStart {
      commitRows(from: previous, startRow: tailStart, rowCount: hiddenEnd - tailStart)
      tailStart = hiddenEnd
    }

    // A seam can move only inside the uncommitted overlap. Never copy
    // bottom fade, a growing footer or a row past the clipped output.
    let ceiling = min(
      previous.height - max(footerHeight, effectiveFooterHeight) - (measuredDimmedDepth ?? 0),
      contentBottom - edgeClearance + acceptedDelta
    )
    if ceiling > tailStart, let (left, right) = matchingColumnBounds(
      width: current.width, leadingStaticWidth: leadingStaticWidth, trailingStaticWidth: trailingStaticWidth
    ) {
      let cut = ScrollingCaptureOverlap.seam(
        previous: previousLuma, current: currentLuma, delta: deltaY,
        lower: tailStart, upper: ceiling, columns: left..<right
      )
      commitRows(from: previous, startRow: tailStart, rowCount: cut - tailStart)
      tailStart = cut
    }
    var tailTop = min(tailStart - deltaY, contentBottom)

    // The height limit clipped this step, so nothing will follow it.
    if acceptedDelta < deltaY {
      let clippedEnd = contentBottom - deltaY + acceptedDelta
      commitRows(from: current, startRow: tailTop, rowCount: clippedEnd - tailTop)
      tailStartRow = contentBottom
      return
    }

    // 滚动中途才浮现的「回到顶部」按钮在投票尚未满三轮前先由单帧对估计保护，
    // 留在未提交尾部里，等后续帧把它上方的真实内容推过安全线后再提交。
    let guardedBottom = current.height - max(footerHeight, effectiveFooterHeight)
    let clean = guardedBottom - edgeClearance - tailTop
    if clean > 0 {
      commitRows(from: current, startRow: tailTop, rowCount: clean)
      tailTop += clean
    }
    tailStartRow = tailTop
  }

  private func commitRows(from raster: RasterImage, startRow: Int, rowCount: Int) {
    guard rowCount > 0 else { return }
    // Copy the rows rather than keep the frame: a long capture commits a strip
    // from every frame, and holding each whole frame made memory grow with the
    // number of steps instead of with the output.
    contentSlices.append(
      ContentSlice(raster: raster.rows(startRow: startRow, rowCount: rowCount), startRow: 0, rowCount: rowCount)
    )
  }

  /// Replaces static sidebar columns across the stitched canvas so sidebars
  /// appear once from the base frame and extend cleanly with their background
  /// and split-view border hairline instead of repeating down the output.
  private func compositeStaticSidebars(
    into pixels: inout [UInt8],
    baseRaster: RasterImage,
    lastRaster: RasterImage,
    outputHeight: Int
  ) {
    let leading = exactSideTracker.exactLeadingWidth
    let trailing = exactSideTracker.exactTrailingWidth
    guard outputHeight > baseRaster.height, leading > 0 || trailing > 0 else { return }
    let bytesPerRow = baseRaster.bytesPerRow
    let baseWidth = baseRaster.width

    func copyColumnBand(
      from source: RasterImage,
      sourceRow: Int,
      toDestinationRow destRow: Int,
      xStart: Int,
      xEnd: Int
    ) {
      let srcOffset = sourceRow * source.bytesPerRow + xStart * 4
      let dstOffset = destRow * bytesPerRow + xStart * 4
      let byteCount = (xEnd - xStart) * 4
      pixels[dstOffset..<(dstOffset + byteCount)] = source.pixels[srcOffset..<(srcOffset + byteCount)]
    }

    func dominantBackgroundColor(xStart: Int, xEnd: Int, borderColumn: Int?) -> (UInt8, UInt8, UInt8, UInt8) {
      let insetStart = borderColumn == xStart ? min(xEnd, xStart + 2) : xStart
      let insetEnd = borderColumn == (xEnd - 1) ? max(insetStart + 1, xEnd - 2) : xEnd
      let yStart = min(baseRaster.height - 1, headerHeight)
      let yEnd = max(yStart + 1, baseRaster.height - footerHeight)
      let yStep = max(1, (yEnd - yStart) / 64)
      let xStep = max(1, (insetEnd - insetStart) / 32)

      var counts: [Int: Int] = [:]
      var sumR: [Int: Int] = [:]
      var sumG: [Int: Int] = [:]
      var sumB: [Int: Int] = [:]
      var sumA: [Int: Int] = [:]

      for y in stride(from: yStart, to: yEnd, by: yStep) {
        let rowOffset = y * baseRaster.bytesPerRow
        for x in stride(from: insetStart, to: insetEnd, by: xStep) {
          let idx = rowOffset + x * 4
          let r = Int(baseRaster.pixels[idx])
          let g = Int(baseRaster.pixels[idx + 1])
          let b = Int(baseRaster.pixels[idx + 2])
          let a = Int(baseRaster.pixels[idx + 3])
          let key = ((r >> 2) << 12) | ((g >> 2) << 6) | (b >> 2)
          counts[key, default: 0] += 1
          sumR[key, default: 0] += r
          sumG[key, default: 0] += g
          sumB[key, default: 0] += b
          sumA[key, default: 0] += a
        }
      }

      guard let bestBucket = counts.max(by: { $0.value < $1.value }), bestBucket.value > 0 else {
        return (248, 248, 248, 255)
      }
      let key = bestBucket.key
      let count = bestBucket.value
      return (
        UInt8(sumR[key, default: 0] / count),
        UInt8(sumG[key, default: 0] / count),
        UInt8(sumB[key, default: 0] / count),
        UInt8(sumA[key, default: 0] / count)
      )
    }

    func uniformBorderColor(at column: Int) -> (UInt8, UInt8, UInt8, UInt8)? {
      guard column >= 0, column < baseWidth else { return nil }
      let yStart = min(baseRaster.height - 1, headerHeight)
      let yEnd = max(yStart + 1, baseRaster.height - footerHeight)
      let yStep = max(1, (yEnd - yStart) / 48)

      var samples: [(r: Int, g: Int, b: Int, a: Int, luma: Int)] = []
      var minLuma = 255
      var maxLuma = 0
      for y in stride(from: yStart, to: yEnd, by: yStep) {
        let idx = y * baseRaster.bytesPerRow + column * 4
        let r = Int(baseRaster.pixels[idx])
        let g = Int(baseRaster.pixels[idx + 1])
        let b = Int(baseRaster.pixels[idx + 2])
        let a = Int(baseRaster.pixels[idx + 3])
        let luma = (r * 299 + g * 587 + b * 114) / 1000
        minLuma = min(minLuma, luma)
        maxLuma = max(maxLuma, luma)
        samples.append((r, g, b, a, luma))
      }
      guard !samples.isEmpty, maxLuma - minLuma <= 12 else { return nil }
      let sorted = samples.sorted { $0.luma < $1.luma }
      let median = sorted[sorted.count / 2]
      return (UInt8(median.r), UInt8(median.g), UInt8(median.b), UInt8(median.a))
    }

    func paintStaticBand(xStart: Int, xEnd: Int, borderColumn: Int?) {
      guard xEnd > xStart else { return }
      let topContentRows = max(0, min(baseRaster.height - footerHeight, outputHeight))
      for y in 0..<topContentRows {
        copyColumnBand(from: baseRaster, sourceRow: y, toDestinationRow: y, xStart: xStart, xEnd: xEnd)
      }

      if footerHeight > 0 {
        for f in 0..<footerHeight {
          let srcRow = lastRaster.height - footerHeight + f
          let dstRow = outputHeight - footerHeight + f
          copyColumnBand(from: lastRaster, sourceRow: srcRow, toDestinationRow: dstRow, xStart: xStart, xEnd: xEnd)
        }
      }

      let extendStart = topContentRows
      let extendEnd = max(extendStart, outputHeight - footerHeight)
      guard extendEnd > extendStart else { return }

      let (bgR, bgG, bgB, bgA) = dominantBackgroundColor(xStart: xStart, xEnd: xEnd, borderColumn: borderColumn)
      for y in extendStart..<extendEnd {
        let rowOffset = y * bytesPerRow
        for x in xStart..<xEnd {
          let idx = rowOffset + x * 4
          pixels[idx] = bgR
          pixels[idx + 1] = bgG
          pixels[idx + 2] = bgB
          pixels[idx + 3] = bgA
        }
      }

      if let borderColumn {
        let candidates = borderColumn == (xEnd - 1)
          ? [borderColumn, borderColumn - 1]
          : [borderColumn, borderColumn + 1]
        for col in candidates where col >= xStart && col < xEnd {
          if let (br, bg, bb, ba) = uniformBorderColor(at: col) {
            for y in extendStart..<extendEnd {
              let idx = y * bytesPerRow + col * 4
              pixels[idx] = br
              pixels[idx + 1] = bg
              pixels[idx + 2] = bb
              pixels[idx + 3] = ba
            }
          }
        }
      }
    }

    if leading > 0 {
      paintStaticBand(xStart: 0, xEnd: leading, borderColumn: leading - 1)
    }
    if trailing > 0 {
      paintStaticBand(xStart: baseWidth - trailing, xEnd: baseWidth, borderColumn: baseWidth - trailing)
    }
  }

  private func makeOffsetVerification(
    previousLuma: ScrollingCaptureLumaPlane,
    currentLuma: ScrollingCaptureLumaPlane,
    headerHeight: Int,
    footerHeight: Int,
    leadingStaticWidth: Int,
    trailingStaticWidth: Int
  ) -> OffsetVerification {
    let columns = matchingColumnBounds(
      width: previousLuma.width,
      leadingStaticWidth: leadingStaticWidth,
      trailingStaticWidth: trailingStaticWidth
    )
    // The rows a pair of frames offers, measured once: the sweeps ask about
    // every offset in the range, and reading the same pixels for each of them
    // took seconds a frame.
    let plan = ScrollingCaptureOffsetVerifier.plan(
      previous: previousLuma,
      current: currentLuma,
      headerHeight: headerHeight,
      footerHeight: verificationFooter(
        footerHeight: footerHeight,
        headerHeight: headerHeight,
        frameHeight: previousLuma.height
      ),
      columnStart: columns?.0 ?? 0,
      columnEnd: columns?.1
    )
    return OffsetVerification(plan: plan, maximumOffset: previousLuma.height)
  }

  private func sliceStartRow(
    for direction: ScrollingCaptureMergeDirection,
    in raster: RasterImage,
    deltaY: Int
  ) -> Int? {
    switch direction {
    case .appendFromBottom:
      let contentBottom = raster.height - footerHeight
      let startRow = contentBottom - deltaY
      return startRow >= headerHeight ? startRow : nil
    case .appendFromTop:
      let startRow = headerHeight
      let contentBottom = raster.height - footerHeight
      return startRow + deltaY <= contentBottom ? startRow : nil
    case .unresolved:
      return nil
    }
  }

  private func contentDifference(
    previous: RasterImage,
    current: RasterImage,
    headerHeight: Int,
    footerHeight: Int,
    leadingStaticWidth: Int,
    trailingStaticWidth: Int
  ) -> Double {
    let contentHeight = previous.height - headerHeight - footerHeight
    guard contentHeight > 24 else { return 255 }

    guard let (xStart, xEnd) = matchingColumnBounds(
      width: previous.width,
      leadingStaticWidth: leadingStaticWidth,
      trailingStaticWidth: trailingStaticWidth
    ) else {
      return 255
    }

    let columnStride = max(2, (xEnd - xStart) / 72)
    let bandHeight = max(12, min(24, contentHeight / 8))
    let bandCount = 8
    var total = 0.0
    var count = 0

    for index in 0..<bandCount {
      let ratio = Double(index + 1) / Double(bandCount + 1)
      let row = headerHeight + min(
        max(0, contentHeight - bandHeight),
        Int(Double(max(0, contentHeight - bandHeight)) * ratio)
      )

      total += previous.blockDifference(
        comparedTo: current,
        startRow: row,
        otherStartRow: row,
        rowCount: bandHeight,
        xStart: xStart,
        xEnd: xEnd,
        columnStride: columnStride,
        rowStride: 2
      )
      count += 1
    }

    return count > 0 ? total / Double(count) : 255
  }

  private func bestMatch(
    previous: RasterImage,
    current: RasterImage,
    verification: OffsetVerification,
    requiresExpectedTravel: Bool,
    headerHeight: Int,
    footerHeight: Int,
    leadingStaticWidth: Int,
    trailingStaticWidth: Int,
    expectedSignedDeltaPixels: Int?,
    requestedDeltaPixels: Int?,
    visionAlignmentEstimate: VisionAlignmentEstimate?,
    searchMode: MatchSearchMode
  ) -> Match? {
    let contentHeight = previous.height - headerHeight - footerHeight
    let expectedDeltaPixels = expectedSignedDeltaPixels.map(abs)
    // A settled viewport lowers the expected step to what Vision measured, but
    // the page may still have travelled the whole step it was asked to, so both
    // distances are plausible and either may confirm a candidate.
    let expectations = [expectedDeltaPixels, requestedDeltaPixels]
      .compactMap { $0 }
      .filter { $0 > 24 }
    guard let broadRange = broadDeltaRange(
      for: contentHeight,
      expectedDeltaPixels: expectedDeltaPixels,
      visionAlignmentEstimate: visionAlignmentEstimate,
      searchMode: searchMode
    ) else { return nil }

    let directions: [ScrollingCaptureMergeDirection]
    if mergeDirection == .unresolved {
      directions = [.appendFromBottom]
    } else {
      directions = [mergeDirection]
    }

    let focusedRange = focusedDeltaRange(
      inside: broadRange,
      expectedDeltaPixels: expectedDeltaPixels,
      visionAlignmentEstimate: visionAlignmentEstimate,
      searchMode: searchMode
    )

    var searchResult = searchBestMatch(
      previous: previous,
      current: current,
      headerHeight: headerHeight,
      footerHeight: footerHeight,
      leadingStaticWidth: leadingStaticWidth,
      trailingStaticWidth: trailingStaticWidth,
      directions: directions,
      deltaRange: focusedRange ?? broadRange,
      expectedDeltaPixels: expectedDeltaPixels,
      visionAlignmentEstimate: visionAlignmentEstimate,
      searchMode: searchMode
    )

    if !isAcceptable(
      searchResult?.best,
      expectedDeltaPixels: expectedDeltaPixels,
      visionAlignmentEstimate: visionAlignmentEstimate,
      searchMode: searchMode
    )
      || isAmbiguous(searchResult, expectedDeltaPixels: expectedDeltaPixels),
      focusedRange != nil
    {
      // Widen the search when the focused window came back with nothing
      // convincing. Whether it produces a candidate or not, the frames still
      // get their say below.
      let broaderResult = searchBestMatch(
        previous: previous,
        current: current,
        headerHeight: headerHeight,
        footerHeight: footerHeight,
        leadingStaticWidth: leadingStaticWidth,
        trailingStaticWidth: trailingStaticWidth,
        directions: directions,
        deltaRange: broadRange,
        expectedDeltaPixels: expectedDeltaPixels,
        visionAlignmentEstimate: visionAlignmentEstimate,
        searchMode: searchMode
      )

      if broaderResult?.best.totalScore ?? .greatestFiniteMagnitude
        < searchResult?.best.totalScore ?? .greatestFiniteMagnitude
      {
        searchResult = broaderResult
      }
    }

    func verdict(_ deltaY: Int) -> ScrollingCaptureOffsetVerifier.Verdict {
      verification.verdict(deltaY)
    }

    // The frames themselves are the authority: if content moved up by this
    // offset, every row that carries contrast lines up across the whole
    // overlap. Scores only propose candidates, because on a page with large
    // flat areas background agrees at every offset, the sampled bands tie, and
    // the scan settles on whichever candidate it happened to see first.
    // What the scroll was asked to travel, confirmed by the frames, is the
    // strongest evidence there is, and the scan measured it to the pixel.
    func matchesExpectedStep(_ deltaY: Int) -> Bool {
      expectations.contains { abs(deltaY - $0) <= max(12, $0 / 10) }
    }

    // Vision is the tie-breaker on a repeating layout, where a wrong repeat of
    // the pattern lines up as convincingly as the true offset. It is not
    // reliable enough on a flat page to overrule an offset the frames confirm
    // at the distance the page was asked to travel.
    func visionConfirms(_ deltaY: Int) -> Bool {
      guard
        let visionAlignmentEstimate,
        visionAlignmentEstimate.agreementCount >= 2,
        visionAlignmentEstimate.deltaY > 0
      else { return false }
      let tolerance = max(24, visionAlignmentEstimate.deltaY / 4)
      return abs(deltaY - visionAlignmentEstimate.deltaY) <= tolerance
    }

    /// The scan's own proposal is taken without a sweep only at the distance the
    /// scroll was asked to travel, or farther when Vision agrees (frames were
    /// missed). A shorter move may be an intermediate frame caught mid-scroll,
    /// so it goes through the sweep, which commits it only when no competing
    /// offset is confirmed.
    func isPlausibleTravel(_ deltaY: Int, visionConfirms: Bool) -> Bool {
      guard let largest = expectations.max() else { return true }
      if matchesExpectedStep(deltaY) { return true }
      // A shorter move goes through the sweep instead, which commits it only
      // when the frames confirm no competing offset.
      return deltaY > largest && visionConfirms
    }

    if let best = searchResult?.best, best.direction == .appendFromBottom,
       verdict(best.deltaY) == .verified,
       fitsAnyExpectation(best.deltaY, expectations: expectations),
       isPlausibleTravel(best.deltaY, visionConfirms: visionConfirms(best.deltaY)) {
      var confirmed = best
      confirmed.confirmedByFrames = true
      return confirmed
    }

    let confirmed = sweptVerifiedMatch(
      deltaRange: broadRange,
      previous: previous,
      current: current,
      searchBest: searchResult?.best,
      expectations: expectations,
      headerHeight: headerHeight,
      footerHeight: footerHeight,
      leadingStaticWidth: leadingStaticWidth,
      trailingStaticWidth: trailingStaticWidth,
      visionAlignmentEstimate: visionAlignmentEstimate,
      requiresExpectedTravel: requiresExpectedTravel,
      verdict: verdict
    )
    if let confirmed {
      return confirmed
    }

    // A viewport of blank page carries nothing to judge: the rows agree however
    // the frames are aligned, so refusing would stall a capture over content
    // that stitches seamlessly at any offset. Take the distance the scroll was
    // asked to travel, as long as the frames do not contradict it.
    if
      let blankStep = expectations.first(where: { verdict($0) == .blank }),
      let metrics = overlapMetrics(
        previous: previous,
        current: current,
        direction: .appendFromBottom,
        deltaY: blankStep,
        headerHeight: headerHeight,
        footerHeight: footerHeight,
        leadingStaticWidth: leadingStaticWidth,
        trailingStaticWidth: trailingStaticWidth
      )
    {
      return Match(
        direction: .appendFromBottom,
        deltaY: blankStep,
        pixelScore: metrics.averageDifference,
        totalScore: metrics.averageDifference,
        strongBandCount: metrics.strongBandCount,
        bandCount: metrics.bandCount,
        worstBandScore: metrics.worstDifference,
        bandVariance: metrics.variance,
        confirmedByFrames: true,
        isBlankOverlap: true
      )
    }

    // Nothing confirmed and no distance to fall back on. The score gates are
    // the last resort, and only where the frames carry too little to judge:
    // committing an offset the frames actively contradict splices together
    // content that was never adjacent.
    guard
      let searchResult,
      verdict(searchResult.best.deltaY) != .rejected,
      isAcceptable(
        searchResult.best,
        expectedDeltaPixels: expectedDeltaPixels,
        visionAlignmentEstimate: visionAlignmentEstimate,
        searchMode: searchMode
      ),
      !isAmbiguous(searchResult, expectedDeltaPixels: expectedDeltaPixels)
    else {
      return nil
    }
    return searchResult.best
  }

  /// A confirmed offset still has to be a plausible step. An intermediate frame
  /// caught mid-scroll really did move a few pixels, so it is confirmed, but
  /// committing it pins later steps to the wrong overlap.
  private func fitsAnyExpectation(_ deltaY: Int, expectations: [Int]) -> Bool {
    guard !expectations.isEmpty else { return true }
    // A page often travels a little less than it was asked to, and farther when
    // frames were missed. Only a small fraction of every plausible distance is
    // implausible.
    return expectations.contains { expectation in
      deltaY <= expectation * 2 && deltaY >= max(18, expectation - max(16, expectation / 3))
    }
  }

  /// Sweeps the plausible range with the verifier and takes the confirmed run
  /// of offsets that best fits how far the scroll was expected to travel. This
  /// is what a flat page needs: judging content rows over the whole overlap
  /// separates offsets that the band scores cannot.
  private func sweptVerifiedMatch(
    deltaRange: ClosedRange<Int>,
    previous: RasterImage,
    current: RasterImage,
    searchBest: Match?,
    expectations: [Int],
    headerHeight: Int,
    footerHeight: Int,
    leadingStaticWidth: Int,
    trailingStaticWidth: Int,
    visionAlignmentEstimate: VisionAlignmentEstimate?,
    requiresExpectedTravel: Bool,
    verdict: (Int) -> ScrollingCaptureOffsetVerifier.Verdict
  ) -> Match? {
    // The band of offsets the frames confirm is only a few pixels wide around a
    // true offset, so a coarse sweep walks straight past it. Step by one pixel
    // across the range the scroll plausibly travelled, and coarsely elsewhere.
    let coarseStep = max(2, (deltaRange.upperBound - deltaRange.lowerBound) / 220)
    var probes: [Int] = []
    for expectation in expectations {
      let fineLower = max(deltaRange.lowerBound, expectation / 2)
      let fineUpper = min(deltaRange.upperBound, expectation * 2)
      if fineLower <= fineUpper {
        probes.append(contentsOf: fineLower...fineUpper)
      }
    }
    // The page does not always deliver its scrolling when it is asked to, so a
    // step can carry the one before it as well and land far outside what was
    // expected. The scan measured this pair without any such assumption, so
    // whatever it proposes is worth confirming.
    for candidate in [searchBest?.deltaY, visionAlignmentEstimate?.deltaY].compactMap({ $0 }) {
      let lower = max(deltaRange.lowerBound, candidate - 8)
      let upper = min(deltaRange.upperBound, candidate + 8)
      if lower <= upper {
        probes.append(contentsOf: lower...upper)
      }
    }
    // Every offset in the range, not a sample of them: the band of offsets the
    // frames confirm can be a single pixel wide, and a coarse walk steps over
    // it. The check reads a grid of a couple of thousand pixels, so sweeping
    // the whole range costs less than the band search it stands in for.
    probes.append(contentsOf: deltaRange.lowerBound...deltaRange.upperBound)

    var runs: [[Int]] = []
    for delta in Set(probes).sorted() where verdict(delta) == .verified {
      if var last = runs.last, let tail = last.last, delta - tail <= coarseStep * 2 {
        last.append(delta)
        runs[runs.count - 1] = last
      } else {
        runs.append([delta])
      }
    }
    guard !runs.isEmpty else { return nil }

    let centers = runs.map { $0[$0.count / 2] }
    func distanceToExpectation(_ center: Int) -> Int {
      expectations.map { abs(center - $0) }.min() ?? Int.max
    }
    let chosenCenter: Int
    if centers.count == 1, let only = centers.first,
       !requiresExpectedTravel || fitsAnyExpectation(only, expectations: expectations) {
      // One confirmed answer needs no tie-breaking, however far the page
      // turned out to travel: a page often moves a fraction of the step it was
      // asked to, and the frames have confirmed this offset over the whole
      // overlap. Unless the previous frame is known to be stale, as after a
      // manual scroll that would not lock: then an offset far from the travel
      // can be a repeat of the layout, and committing it skips content.
      chosenCenter = only
    } else if let nearest = centers.filter({ center in
      expectations.contains { abs(center - $0) <= max(16, $0 * 15 / 100) }
    }).min(by: { distanceToExpectation($0) < distanceToExpectation($1) }) {
      // Several confirmed offsets mean the frames alone cannot say which is
      // real — a repeating layout lines up at more than one distance, and one
      // of them may be an intermediate frame caught mid-scroll. Only an offset
      // close to the step the scroll was asked to make is safe then.
      chosenCenter = nearest
    } else {
      return nil
    }

    guard
      let chosenRun = runs.first(where: { $0[$0.count / 2] == chosenCenter }),
      let runStart = chosenRun.first,
      let runEnd = chosenRun.last
    else { return nil }

    // A flat page confirms a wide band of offsets, so the run says which
    // neighbourhood is right, not which pixel. The scan measured to the pixel,
    // so its answer wins whenever it falls inside the confirmed run.
    var deltaY = chosenCenter
    if let searchBest, searchBest.direction == .appendFromBottom,
       searchBest.deltaY >= runStart - coarseStep, searchBest.deltaY <= runEnd + coarseStep,
       verdict(searchBest.deltaY) == .verified {
      deltaY = searchBest.deltaY
    } else if let expectation = expectations.first(where: {
      $0 >= runStart - coarseStep && $0 <= runEnd + coarseStep && verdict($0) == .verified
    }) {
      // Otherwise a distance the scroll was asked to travel, when the frames
      // confirm it, beats the middle of a band.
      deltaY = expectation
    } else {
      var refined: [Int] = []
      let lower = max(deltaRange.lowerBound, chosenCenter - coarseStep)
      let upper = min(deltaRange.upperBound, chosenCenter + coarseStep)
      for delta in lower...upper where verdict(delta) == .verified {
        refined.append(delta)
      }
      if !refined.isEmpty { deltaY = refined[refined.count / 2] }
    }

    guard deltaY >= ScrollingCaptureStitcher.minimumConfirmedDelta else { return nil }

    guard let metrics = overlapMetrics(
      previous: previous,
      current: current,
      direction: .appendFromBottom,
      deltaY: deltaY,
      headerHeight: headerHeight,
      footerHeight: footerHeight,
      leadingStaticWidth: leadingStaticWidth,
      trailingStaticWidth: trailingStaticWidth
    ) else { return nil }

    return Match(
      direction: .appendFromBottom,
      deltaY: deltaY,
      pixelScore: metrics.averageDifference,
      totalScore: metrics.averageDifference,
      strongBandCount: metrics.strongBandCount,
      bandCount: metrics.bandCount,
      worstBandScore: metrics.worstDifference,
      bandVariance: metrics.variance,
      confirmedByFrames: true
    )
  }

  private func broadDeltaRange(
    for contentHeight: Int,
    expectedDeltaPixels: Int?,
    visionAlignmentEstimate: VisionAlignmentEstimate?,
    searchMode: MatchSearchMode
  ) -> ClosedRange<Int>? {
    let defaultMinOverlap = max(160, Int(Double(contentHeight) * 0.26))
    let aggressiveMinOverlap = max(96, Int(Double(contentHeight) * 0.16))
    let defaultMinDelta = max(14, min(120, contentHeight / 28))
    let signalMinDelta: Int
    let signalMinOverlap: Int

    if searchMode == .guided, let expectedDeltaPixels, expectedDeltaPixels > 0 {
      signalMinDelta = max(12, expectedDeltaPixels / 2)
      signalMinOverlap = contentHeight - expectedDeltaPixels
    } else if searchMode == .guided, let lastMatch {
      signalMinDelta = max(12, lastMatch.deltaY / 2)
      signalMinOverlap = contentHeight - lastMatch.deltaY
    } else {
      signalMinDelta = defaultMinDelta
      signalMinOverlap = defaultMinOverlap
    }

    var minimumOverlapFloor = aggressiveMinOverlap
    var preferredMinimumOverlap = signalMinOverlap

    if let visionAlignmentEstimate, visionAlignmentEstimate.deltaY > 0 {
      let visionOverlapFloor = visionAlignmentEstimate.agreementCount >= 2
        ? max(56, Int(Double(contentHeight) * 0.08))
        : aggressiveMinOverlap
      minimumOverlapFloor = min(minimumOverlapFloor, visionOverlapFloor)
      preferredMinimumOverlap = min(
        preferredMinimumOverlap,
        max(visionOverlapFloor, contentHeight - visionAlignmentEstimate.deltaY)
      )
    }

    let minDelta = min(defaultMinDelta, signalMinDelta)
    let minOverlap = max(minimumOverlapFloor, min(defaultMinOverlap, preferredMinimumOverlap))
    let maxDelta = max(minDelta, contentHeight - minOverlap)
    return maxDelta > minDelta ? minDelta...maxDelta : nil
  }

  private func focusedDeltaRange(
    inside broadRange: ClosedRange<Int>,
    expectedDeltaPixels: Int?,
    visionAlignmentEstimate: VisionAlignmentEstimate?,
    searchMode: MatchSearchMode
  ) -> ClosedRange<Int>? {
    guard searchMode == .guided || visionAlignmentEstimate != nil else { return nil }

    var centers: [Int] = []

    if let expectedDeltaPixels, expectedDeltaPixels > 0 {
      centers.append(clamp(expectedDeltaPixels, to: broadRange))
    }

    if let lastMatch, lastMatchAgreesWithExpected(
      lastMatchDelta: lastMatch.deltaY,
      expectedDeltaPixels: expectedDeltaPixels
    ) {
      centers.append(clamp(lastMatch.deltaY, to: broadRange))
    }

    if let visionAlignmentEstimate, visionAlignmentEstimate.deltaY > 0 {
      let clampedVisionDelta = clamp(visionAlignmentEstimate.deltaY, to: broadRange)
      let repeatCount = max(2, visionAlignmentEstimate.agreementCount + 1)
      for _ in 0..<repeatCount {
        centers.append(clampedVisionDelta)
      }
    }

    guard !centers.isEmpty else { return nil }

    let center = Int(round(Double(centers.reduce(0, +)) / Double(centers.count)))
    let spread = max(28, min(96, center / 2 + 12))
    let lower = max(broadRange.lowerBound, center - spread)
    let upper = min(broadRange.upperBound, center + spread)
    return lower < upper ? lower...upper : nil
  }

  private func searchBestMatch(
    previous: RasterImage,
    current: RasterImage,
    headerHeight: Int,
    footerHeight: Int,
    leadingStaticWidth: Int,
    trailingStaticWidth: Int,
    directions: [ScrollingCaptureMergeDirection],
    deltaRange: ClosedRange<Int>,
    expectedDeltaPixels: Int?,
    visionAlignmentEstimate: VisionAlignmentEstimate?,
    searchMode: MatchSearchMode
  ) -> MatchSearchResult? {
    let contentHeight = previous.height - headerHeight - footerHeight
    let coarseStep = max(2, min(10, contentHeight / 160))
    var coarseCandidates: [Match] = []

    for direction in directions {
      for delta in stride(from: deltaRange.lowerBound, through: deltaRange.upperBound, by: coarseStep) {
        guard let metrics = overlapMetrics(
          previous: previous,
          current: current,
          direction: direction,
          deltaY: delta,
          headerHeight: headerHeight,
          footerHeight: footerHeight,
          leadingStaticWidth: leadingStaticWidth,
          trailingStaticWidth: trailingStaticWidth
        ) else {
          continue
        }

        let totalScore = metrics.averageDifference
          + consistencyPenalty(for: metrics, searchMode: searchMode)
          + priorPenalty(
          deltaY: delta,
          expectedDeltaPixels: expectedDeltaPixels,
          visionAlignmentEstimate: visionAlignmentEstimate,
          direction: direction,
          searchMode: searchMode
        )

        let candidate = Match(
          direction: direction,
          deltaY: delta,
          pixelScore: metrics.averageDifference,
          totalScore: totalScore,
          strongBandCount: metrics.strongBandCount,
          bandCount: metrics.bandCount,
          worstBandScore: metrics.worstDifference,
          bandVariance: metrics.variance
        )

        coarseCandidates.append(candidate)
      }
    }

    guard
      let coarseBest = coarseCandidates.min(by: { $0.totalScore < $1.totalScore })
    else {
      return nil
    }

    let refineRadius = max(8, coarseStep * 2)
    let refineStart = max(deltaRange.lowerBound, coarseBest.deltaY - refineRadius)
    let refineEnd = min(deltaRange.upperBound, coarseBest.deltaY + refineRadius)
    var refinedBest = coarseBest

    for delta in refineStart...refineEnd {
      guard let metrics = overlapMetrics(
        previous: previous,
        current: current,
        direction: coarseBest.direction,
        deltaY: delta,
        headerHeight: headerHeight,
        footerHeight: footerHeight,
        leadingStaticWidth: leadingStaticWidth,
        trailingStaticWidth: trailingStaticWidth
      ) else {
        continue
      }

      let totalScore = metrics.averageDifference
        + consistencyPenalty(for: metrics, searchMode: searchMode)
        + priorPenalty(
        deltaY: delta,
        expectedDeltaPixels: expectedDeltaPixels,
        visionAlignmentEstimate: visionAlignmentEstimate,
        direction: coarseBest.direction,
        searchMode: searchMode
      )

      if totalScore < refinedBest.totalScore {
        refinedBest = Match(
          direction: coarseBest.direction,
          deltaY: delta,
          pixelScore: metrics.averageDifference,
          totalScore: totalScore,
          strongBandCount: metrics.strongBandCount,
          bandCount: metrics.bandCount,
          worstBandScore: metrics.worstDifference,
          bandVariance: metrics.variance
        )
      }
    }

    let ambiguityWindow = max(24, coarseStep * 3)
    let runnerUp = coarseCandidates
      .filter { candidate in
        candidate.direction != refinedBest.direction || abs(candidate.deltaY - refinedBest.deltaY) > ambiguityWindow
      }
      .min(by: { $0.totalScore < $1.totalScore })

    return MatchSearchResult(best: refinedBest, runnerUp: runnerUp)
  }

  private func overlapMetrics(
    previous: RasterImage,
    current: RasterImage,
    direction: ScrollingCaptureMergeDirection,
    deltaY: Int,
    headerHeight: Int,
    footerHeight: Int,
    leadingStaticWidth: Int,
    trailingStaticWidth: Int
  ) -> OverlapMetrics? {
    let contentHeight = previous.height - headerHeight - footerHeight
    let overlapHeight = contentHeight - deltaY
    guard overlapHeight > 24 else { return nil }

    guard let (xStart, xEnd) = matchingColumnBounds(
      width: previous.width,
      leadingStaticWidth: leadingStaticWidth,
      trailingStaticWidth: trailingStaticWidth
    ) else {
      return nil
    }

    let columnStride = max(2, (xEnd - xStart) / 72)
    let bandCount = min(10, max(6, overlapHeight / 80))
    let bandHeight = max(12, min(28, overlapHeight / max(3, bandCount + 1)))
    var differences: [Double] = []
    differences.reserveCapacity(bandCount)

    for index in 0..<bandCount {
      let ratio = Double(index + 1) / Double(bandCount + 1)
      let rowOffset = min(
        max(0, overlapHeight - bandHeight),
        Int(Double(max(0, overlapHeight - bandHeight)) * ratio)
      )

      let previousRow: Int
      let currentRow: Int

      switch direction {
      case .appendFromBottom:
        previousRow = headerHeight + deltaY + rowOffset
        currentRow = headerHeight + rowOffset
      case .appendFromTop:
        previousRow = headerHeight + rowOffset
        currentRow = headerHeight + deltaY + rowOffset
      case .unresolved:
        return nil
      }

      let difference = previous.blockDifference(
        comparedTo: current,
        startRow: previousRow,
        otherStartRow: currentRow,
        rowCount: bandHeight,
        xStart: xStart,
        xEnd: xEnd,
        columnStride: columnStride,
        rowStride: 2
      )
      differences.append(difference)
    }

    guard !differences.isEmpty else { return nil }

    let averageDifference = differences.reduce(0.0, +) / Double(differences.count)
    let strongThreshold = max(8.2, min(10.5, averageDifference * 0.92))
    let strongBandCount = differences.filter { $0 <= strongThreshold }.count
    let worstDifference = differences.max() ?? averageDifference
    let variance = differences.reduce(0.0) { partialResult, difference in
      let delta = difference - averageDifference
      return partialResult + delta * delta
    } / Double(differences.count)

    return OverlapMetrics(
      averageDifference: averageDifference,
      strongBandCount: strongBandCount,
      bandCount: differences.count,
      worstDifference: worstDifference,
      variance: variance
    )
  }

  private func consistencyPenalty(
    for metrics: OverlapMetrics,
    searchMode: MatchSearchMode
  ) -> Double {
    guard metrics.bandCount > 0 else { return 255 }

    let strongRatio = Double(metrics.strongBandCount) / Double(metrics.bandCount)
    let weakBandCount = max(0, metrics.bandCount - metrics.strongBandCount)
    var penalty = Double(weakBandCount) * (searchMode == .guided ? 1.1 : 0.9)

    if strongRatio < 0.5 {
      penalty += (0.5 - strongRatio) * (searchMode == .guided ? 9 : 7)
    }

    if metrics.worstDifference > 18 {
      penalty += min(6, (metrics.worstDifference - 18) * 0.4)
    }

    if metrics.variance > 14 {
      penalty += min(5, (metrics.variance - 14) * 0.3)
    }

    return penalty
  }

  private func priorPenalty(
    deltaY: Int,
    expectedDeltaPixels: Int?,
    visionAlignmentEstimate: VisionAlignmentEstimate?,
    direction: ScrollingCaptureMergeDirection,
    searchMode: MatchSearchMode
  ) -> Double {
    var penalty = 0.0

    if searchMode == .guided, let expectedDeltaPixels, expectedDeltaPixels > 0 {
      penalty += deviationPenalty(candidate: deltaY, expected: expectedDeltaPixels, weight: 22)

      let largeLeapThreshold = max(expectedDeltaPixels * 2, expectedDeltaPixels + 180)
      if deltaY > largeLeapThreshold {
        penalty += 14
      }
    }

    if searchMode == .guided, let lastMatch, lastMatchAgreesWithExpected(
      lastMatchDelta: lastMatch.deltaY,
      expectedDeltaPixels: expectedDeltaPixels
    ) {
      penalty += deviationPenalty(candidate: deltaY, expected: lastMatch.deltaY, weight: 18)

      let largeLeapThreshold = max(lastMatch.deltaY * 2, lastMatch.deltaY + 160)
      if deltaY > largeLeapThreshold {
        penalty += 10
      }
    }

    if let visionAlignmentEstimate, visionAlignmentEstimate.deltaY > 0 {
      let agreementBonus = Double(max(0, visionAlignmentEstimate.agreementCount - 1)) * 6.0
      let spreadDiscount = Double(min(visionAlignmentEstimate.deltaSpread, 12)) * 0.4
      let weight = (searchMode == .guided ? 24.0 : 30.0) + agreementBonus - spreadDiscount
      penalty += deviationPenalty(candidate: deltaY, expected: visionAlignmentEstimate.deltaY, weight: weight)

      let largeLeapThreshold = max(
        visionAlignmentEstimate.deltaY * 2,
        visionAlignmentEstimate.deltaY + max(96, 148 - visionAlignmentEstimate.agreementCount * 18)
      )
      if deltaY > largeLeapThreshold {
        penalty += searchMode == .guided ? 8 : 12
      }
    }

    if mergeDirection != .unresolved && direction != mergeDirection {
      penalty += 1_000
    }

    return penalty
  }

  private func deviationPenalty(candidate: Int, expected: Int, weight: Double) -> Double {
    let baseline = max(1, expected)
    let deviation = Double(abs(candidate - expected)) / Double(baseline)
    return deviation * weight
  }

  private func lastMatchAgreesWithExpected(
    lastMatchDelta: Int,
    expectedDeltaPixels: Int?
  ) -> Bool {
    guard let expectedDeltaPixels, expectedDeltaPixels > 0 else { return true }
    let tolerance = max(28, expectedDeltaPixels / 2)
    return abs(lastMatchDelta - expectedDeltaPixels) <= tolerance
  }

  private func isVerifiedSettledPartialMatch(
    _ match: Match,
    expectedDeltaPixels: Int,
    visionAlignmentEstimate: VisionAlignmentEstimate?,
    allowed: Bool
  ) -> Bool {
    guard allowed, match.deltaY < expectedDeltaPixels,
          let estimate = visionAlignmentEstimate, estimate.agreementCount >= 2 else { return false }
    return abs(estimate.deltaY - match.deltaY) <= 2
      && match.pixelScore < 2
      && match.bandVariance < 2
      && matcherConfidence(for: match) >= 0.9
  }

  private func stronglyContradictsKnownStep(
    _ match: Match,
    expectedDeltaPixels: Int,
    visionAlignmentEstimate: VisionAlignmentEstimate?
  ) -> Bool {
    let error = abs(match.deltaY - expectedDeltaPixels)
    let tooLarge = error > max(48, Int(Double(expectedDeltaPixels) * 1.35))
    let tooSmall = match.deltaY < max(18, expectedDeltaPixels / 2)
    guard tooLarge || tooSmall else { return false }

    let confidence = matcherConfidence(for: match)
    let visionDelta = visionAlignmentEstimate?.deltaY ?? 0
    let independentlyStrong =
      confidence >= 0.88
      && match.pixelScore < 6.5
      && (visionAlignmentEstimate?.agreementCount ?? 0) >= 2
      && visionDelta > 0
      && abs(visionDelta - match.deltaY) <= max(24, expectedDeltaPixels / 4)
      && error <= max(56, Int(Double(expectedDeltaPixels) * 0.65))

    return !independentlyStrong
  }

  private func isAcceptable(
    _ match: Match?,
    expectedDeltaPixels: Int?,
    visionAlignmentEstimate: VisionAlignmentEstimate?,
    searchMode: MatchSearchMode
  ) -> Bool {
    guard let match else { return false }

    switch searchMode {
    case .guided:
      guard match.pixelScore < 18 && match.totalScore < 28 else { return false }
    case .recovery:
      guard match.pixelScore < 20.5 && match.totalScore < 31 else { return false }
    }

    let requiredStrongBands = searchMode == .guided
      ? max(3, match.bandCount / 2)
      : max(3, match.bandCount / 3)
    let bandCredit = max(0, (visionAlignmentEstimate?.agreementCount ?? 0) - 1)
    if match.strongBandCount + bandCredit < requiredStrongBands && match.pixelScore > 8.8 {
      return false
    }

    if match.worstBandScore > (searchMode == .guided ? 26 : 29), match.bandVariance > 18 {
      return false
    }

    if let expectedDeltaPixels, expectedDeltaPixels > 0 {
      let tolerance = max(28, expectedDeltaPixels)
      if abs(match.deltaY - expectedDeltaPixels) > tolerance && match.pixelScore > 9.5 {
        return false
      }
    }

    if let visionAlignmentEstimate, visionAlignmentEstimate.deltaY > 0 {
      let tolerance = searchMode == .guided
        ? max(20, visionAlignmentEstimate.deltaY / max(2, visionAlignmentEstimate.agreementCount))
        : max(32, Int(Double(visionAlignmentEstimate.deltaY) * 0.65))
      if abs(match.deltaY - visionAlignmentEstimate.deltaY) > tolerance && match.pixelScore > 10.5 {
        return false
      }
    }

    return true
  }

  private func isAmbiguous(
    _ searchResult: MatchSearchResult?,
    expectedDeltaPixels: Int?
  ) -> Bool {
    guard
      let searchResult,
      let runnerUp = searchResult.runnerUp
    else {
      return false
    }

    let best = searchResult.best
    let scoreGap = runnerUp.totalScore - best.totalScore
    let pixelGap = runnerUp.pixelScore - best.pixelScore
    let deltaGap = abs(runnerUp.deltaY - best.deltaY)
    let directionConflict = runnerUp.direction != best.direction

    if directionConflict && scoreGap < 2.4 {
      return true
    }

    if deltaGap >= max(40, best.deltaY / 3) && scoreGap < 1.3 {
      return true
    }

    if deltaGap >= max(28, best.deltaY / 4) && pixelGap < 0.9 && best.pixelScore > 8.5 {
      return true
    }

    if best.pixelScore > 14 && scoreGap < 2.0 {
      return true
    }

    if let expectedDeltaPixels, expectedDeltaPixels > 0 {
      let tolerance = max(56, expectedDeltaPixels / 2)
      if abs(best.deltaY - expectedDeltaPixels) > tolerance && scoreGap < 3.2 {
        return true
      }
    }

    return false
  }

  private func matcherConfidence(for match: Match) -> Double {
    let pixelComponent = max(0, 1 - match.pixelScore / 20)
    let totalComponent = max(0, 1 - match.totalScore / 32)
    let strongBandComponent = Double(match.strongBandCount) / Double(max(1, match.bandCount))
    let variancePenalty = min(1, match.bandVariance / 30)

    let confidence =
      pixelComponent * 0.4 +
      totalComponent * 0.3 +
      strongBandComponent * 0.2 +
      (1 - variancePenalty) * 0.1

    return min(1, max(0, confidence))
  }

  private func shouldValidateFastGuidedMatch(
    _ match: Match?,
    visionAlignmentEstimate: VisionAlignmentEstimate?
  ) -> Bool {
    guard let match else { return true }
    guard let visionAlignmentEstimate, visionAlignmentEstimate.deltaY > 0 else { return false }

    return matcherConfidence(for: match) < 0.82
      || fastGuidedMatchDisagreesWithVision(match, visionAlignmentEstimate: visionAlignmentEstimate)
  }

  private func fastGuidedMatchDisagreesWithVision(
    _ match: Match?,
    visionAlignmentEstimate: VisionAlignmentEstimate?
  ) -> Bool {
    guard let match, let visionAlignmentEstimate, visionAlignmentEstimate.deltaY > 0 else { return false }

    let tolerance: Int
    if visionAlignmentEstimate.agreementCount >= 2 {
      tolerance = max(18, visionAlignmentEstimate.deltaY / 3)
    } else {
      tolerance = max(32, visionAlignmentEstimate.deltaY / 2)
    }

    return abs(match.deltaY - visionAlignmentEstimate.deltaY) > tolerance
  }

  private func hasStrongVisionMovement(_ visionAlignmentEstimate: VisionAlignmentEstimate?) -> Bool {
    guard let visionAlignmentEstimate else { return false }
    return visionAlignmentEstimate.agreementCount >= 2 && visionAlignmentEstimate.deltaY >= 10
  }

  private func isLikelyDuplicateBoundary(
    frameDifference: Double,
    match: Match?,
    expectedDeltaPixels: Int?,
    visionAlignmentEstimate: VisionAlignmentEstimate?
  ) -> Bool {
    guard frameDifference < 8.5 else { return false }
    guard !hasStrongVisionMovement(visionAlignmentEstimate) else { return false }
    guard let match else { return true }

    let priorDelta = lastMatch?.deltaY ?? 0
    let baselineDelta = max(priorDelta, expectedDeltaPixels ?? 0)
    let suspiciousDeltaCeiling = max(18, min(36, max(baselineDelta / 2, priorDelta / 3)))
    let suspiciousExpectedMismatch = baselineDelta > 0 && match.deltaY < max(18, baselineDelta / 2)
    let lowConfidence = matcherConfidence(for: match) < 0.84

    return lowConfidence || suspiciousExpectedMismatch || match.deltaY <= suspiciousDeltaCeiling
  }

  private func clamp(_ value: Int, to range: ClosedRange<Int>) -> Int {
    min(range.upperBound, max(range.lowerBound, value))
  }

  private func estimateVisionAlignment(
    previous: RasterImage,
    current: RasterImage,
    headerHeight: Int,
    footerHeight: Int,
    leadingStaticWidth: Int,
    trailingStaticWidth: Int
  ) -> VisionAlignmentEstimate? {
    guard let (xStart, xEnd) = matchingColumnBounds(
      width: previous.width,
      leadingStaticWidth: leadingStaticWidth,
      trailingStaticWidth: trailingStaticWidth
    ) else {
      return nil
    }

    let contentHeight = previous.height - headerHeight - footerHeight
    guard contentHeight > 80 else { return nil }

    let verticalTrim = min(24, max(6, contentHeight / 24))
    let startRow = headerHeight + verticalTrim
    let rowCount = contentHeight - verticalTrim * 2
    guard rowCount > 64 else { return nil }

    var regions: [(xStart: Int, xEnd: Int, startRow: Int, rowCount: Int)] = [
      (xStart, xEnd, startRow, rowCount)
    ]

    let contentWidth = xEnd - xStart
    if contentWidth > 220 {
      let horizontalTrim = max(14, min(36, contentWidth / 8))
      regions.append((
        xStart + horizontalTrim,
        xEnd - horizontalTrim,
        startRow,
        rowCount
      ))
    }

    if rowCount > 170 {
      let centeredRowCount = max(96, Int(Double(rowCount) * 0.72))
      let centeredStartRow = startRow + (rowCount - centeredRowCount) / 2
      regions.append((xStart, xEnd, centeredStartRow, centeredRowCount))
    }

    var samples: [Int] = []

    for region in regions {
      if let delta = estimateVisionTranslation(
        previous: previous,
        current: current,
        xStart: region.xStart,
        xEnd: region.xEnd,
        startRow: region.startRow,
        rowCount: region.rowCount
      ) {
        samples.append(delta)
      }
    }

    guard !samples.isEmpty else { return nil }

    let sortedSamples = samples.sorted()
    var bestCluster: [Int] = []

    for sample in sortedSamples {
      let tolerance = max(6, sample / 10)
      let cluster = sortedSamples.filter { abs($0 - sample) <= tolerance }
      if cluster.count > bestCluster.count {
        bestCluster = cluster
      }
    }

    let chosenSamples = bestCluster.isEmpty ? sortedSamples : bestCluster
    let medianIndex = chosenSamples.count / 2
    let deltaY = chosenSamples[medianIndex]
    let deltaSpread = max(0, (chosenSamples.last ?? deltaY) - (chosenSamples.first ?? deltaY))

    return VisionAlignmentEstimate(
      deltaY: deltaY,
      agreementCount: chosenSamples.count,
      observedCount: samples.count,
      deltaSpread: deltaSpread
    )
  }

  private func estimateVisionTranslation(
    previous: RasterImage,
    current: RasterImage,
    xStart: Int,
    xEnd: Int,
    startRow: Int,
    rowCount: Int
  ) -> Int? {
    guard
      let previousImage = previous.makeCroppedCGImage(
        xStart: xStart,
        xEnd: xEnd,
        startRow: startRow,
        rowCount: rowCount
      ),
      let currentImage = current.makeCroppedCGImage(
        xStart: xStart,
        xEnd: xEnd,
        startRow: startRow,
        rowCount: rowCount
      )
    else {
      return nil
    }

    let request = VNTranslationalImageRegistrationRequest(
      targetedCGImage: currentImage,
      options: [:],
      completionHandler: nil
    )
    let handler = VNSequenceRequestHandler()

    do {
      try handler.perform([request], on: previousImage)
    } catch {
      return nil
    }

    guard let observation = request.results?.first as? VNImageTranslationAlignmentObservation else {
      return nil
    }

    let transform = observation.alignmentTransform
    let horizontalShift = abs(transform.tx)
    let verticalShift = abs(transform.ty)

    guard horizontalShift.isFinite, verticalShift.isFinite else { return nil }
    guard verticalShift >= 6 else { return nil }
    guard horizontalShift <= max(10, CGFloat(previousImage.width) * 0.03) else { return nil }

    let deltaY = Int(round(verticalShift))
    let maxUsefulDelta = max(18, rowCount - max(72, Int(Double(rowCount) * 0.12)))
    guard deltaY <= maxUsefulDelta else { return nil }

    return deltaY
  }

  private func matchingColumnBounds(
    width: Int,
    leadingStaticWidth: Int,
    trailingStaticWidth: Int
  ) -> (Int, Int)? {
    let safetyInset = max(10, width / 48)
    let xStart = max(leadingStaticWidth, leadingStaticWidth + safetyInset)
    let xEnd = min(width, width - trailingStaticWidth - safetyInset)
    guard xEnd - xStart >= max(48, width / 5) else {
      let fallbackStart = min(max(0, leadingStaticWidth), max(0, width - 2))
      let fallbackEnd = max(fallbackStart + 1, width - trailingStaticWidth)
      return fallbackEnd - fallbackStart >= max(40, width / 6)
        ? (fallbackStart, fallbackEnd)
        : nil
    }

    return (xStart, xEnd)
  }
}
