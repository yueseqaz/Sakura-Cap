// Derived from Rockshot (BSD-3-Clause), see ThirdParty/rockshot/LICENSE.
// [POS]: 长截图自动滚动策略：步长、节拍、停稳与重试/停止判定。
import Foundation

enum ScrollingCapturePhase {
  case ready
  case capturing
  case finalizing
  case saving
}

enum ScrollingCaptureAutoScrollStitchAction: Equatable {
  case keepScrolling
  case retryStep
  case retryCommit
  case stopScrolling
  case finishCapture
}

enum ScrollingCaptureAutoScrollPhase: Equatable {
  case idle
  case emittingBoundedStep
  case waitingForSettle
  case requestingCommit
  case waitingForCommitResult
  case decidingNextAction
}

enum ScrollingCaptureAutoScrollStopReason: Equatable {
  case none
  case userToggle
  case finishRequested
  case cancelRequested
}

enum ScrollingCaptureAutoScrollPolicy {
  struct StepPlan: Equatable {
    let tickCount: Int
    let postedDistancePoints: CGFloat
    let tickIntervalNanoseconds: UInt64
    let settleNanoseconds: UInt64
  }

  static let hoverPadding: CGFloat = 16
  static let alignmentFailureStopThreshold = 5
  /// Scroll steps that must all come back with nothing new before the page is
  /// called finished.
  ///
  /// A page stops short of its end for reasons that pass: it is loading the
  /// next stretch, an animation is still running, or it swallowed the step
  /// while a sticky element settled. One quiet step says nothing, so the end is
  /// only believed after ten of them, each one a real scroll, and any step
  /// that appends resets the count.
  static let noMovementFinishThreshold = 10
  // Keep display-paced input while advancing enough per commit to avoid crawling
  // on tall selections, retaining the existing viewport overlap bound.
  static let wheelDeltaY: Int32 = -8
  static let tickIntervalNanoseconds: UInt64 = 16_000_000
  // Short steps keep most of the viewport overlapping the last one, which is
  // what alignment has to work with; long steps on a page with large flat
  // areas leave too little in common to match. Whether the page has finished
  // scrolling is decided by watching its frames go quiet
  // (ScrollingCaptureFrameStability), not by a fixed pause: a 300ms pause on
  // every step stopped the page for longer than it moved, and the capture
  // advanced in visible jerks. This only lets the last tick reach the page.
  static let settleNanoseconds: UInt64 = 50_000_000
  static let retrySettleNanoseconds: UInt64 = 450_000_000
  static let pausedIntervalNanoseconds: UInt64 = 150_000_000
  static let freshFrameTimeoutNanoseconds: UInt64 = 600_000_000
  static let targetViewportFraction: CGFloat = 0.12
  static let maxSafeViewportFraction: CGFloat = 0.15
  /// Two wheel ticks. A single tick is 8 px on a 1x display, which never
  /// aligned; two ticks aligned on every region height tried.
  static let minStepPoints: CGFloat = 16
  static let maxStepPoints: CGFloat = 120
  /// Hard ceiling for small selections, where the minimum step outweighs the
  /// viewport fractions above. Still leaves most of the viewport overlapping.
  static let maxSmallRegionFraction: CGFloat = 0.35

  static func canToggle(
    phase: ScrollingCapturePhase,
    acceptedFrameCount: Int,
    isAutoScrolling: Bool
  ) -> Bool {
    switch phase {
    case .capturing:
      return isAutoScrolling || acceptedFrameCount > 0
    case .ready, .finalizing, .saving:
      return false
    }
  }

  /// Safe interior point for warping the cursor when the user clicks Auto Scroll on
  /// the external HUD: slightly left of center avoids right-edge scrollbars while staying
  /// comfortably inside the scrollable content area.
  static func safeInteriorTargetPoint(in selectedRect: CGRect) -> CGPoint {
    let insetX = min(24, selectedRect.width * 0.2)
    let insetY = min(24, selectedRect.height * 0.2)
    let rawX = selectedRect.minX + selectedRect.width * 0.45
    let clampedX = min(max(rawX, selectedRect.minX + insetX), selectedRect.maxX - insetX)
    let clampedY = min(max(selectedRect.midY, selectedRect.minY + insetY), selectedRect.maxY - insetY)
    return CGPoint(x: clampedX.rounded(), y: clampedY.rounded())
  }

  static func scrollTargetPoint(mouseLocation: CGPoint, selectedRect: CGRect) -> CGPoint? {
    let hoverRect = selectedRect.insetBy(dx: -hoverPadding, dy: -hoverPadding)
    guard hoverRect.contains(mouseLocation) else { return nil }
    // Padding keeps the pause forgiving without sending input to a neighboring pane.
    return CGPoint(
      x: min(max(mouseLocation.x, selectedRect.minX + 1), selectedRect.maxX - 1),
      y: min(max(mouseLocation.y, selectedRect.minY + 1), selectedRect.maxY - 1)
    )
  }

  static func stepDistancePoints(regionHeight: CGFloat) -> CGFloat {
    let height = max(1, regionHeight)
    let preferred = min(height * targetViewportFraction, height * maxSafeViewportFraction)
    // The minimum wins over the viewport fractions: on a small selection they
    // would ask for a single wheel tick, a move the stitcher could not align,
    // and every other step failed until Auto Scroll stopped.
    let step = min(maxStepPoints, max(minStepPoints, preferred))
    return min(step, max(1, height * maxSmallRegionFraction))
  }

  static func tickCount(forStepDistancePoints step: CGFloat) -> Int {
    let tickMagnitude = CGFloat(abs(wheelDeltaY))
    guard tickMagnitude > 0 else { return 1 }
    return max(1, Int((step / tickMagnitude).rounded(.down)))
  }

  static func stepPlan(regionHeight: CGFloat, isRetry: Bool) -> StepPlan {
    let fullStep = stepDistancePoints(regionHeight: regionHeight)
    let step = isRetry ? min(fullStep, max(minStepPoints, fullStep * 0.55)) : fullStep
    let ticks = tickCount(forStepDistancePoints: step)
    return StepPlan(
      tickCount: ticks,
      postedDistancePoints: CGFloat(ticks) * CGFloat(abs(wheelDeltaY)),
      tickIntervalNanoseconds: tickIntervalNanoseconds,
      settleNanoseconds: isRetry ? retrySettleNanoseconds : settleNanoseconds
    )
  }

  static func expectedSignedDeltaPixels(
    postedDistancePoints: CGFloat,
    observedDistancePoints: CGFloat,
    scaleFactor: CGFloat
  ) -> Int {
    let scale = max(scaleFactor, 1)
    let observedPixels = Int(round(observedDistancePoints * scale))
    if abs(observedPixels) > 2 {
      return observedPixels
    }

    let sign: CGFloat = wheelDeltaY < 0 ? -1 : 1
    return Int(round(abs(postedDistancePoints) * scale * sign))
  }

  static func isCommitFrameEligible(
    capturedAt: TimeInterval,
    lastSyntheticEventAt: TimeInterval?
  ) -> Bool {
    guard let lastSyntheticEventAt else { return true }
    return capturedAt > lastSyntheticEventAt
  }

  static func stitchAction(
    for update: ScrollingCaptureStitchUpdate,
    consecutiveNoMovementCount: Int = 0
  ) -> ScrollingCaptureAutoScrollStitchAction {
    switch update.outcome {
    case .reachedHeightLimit:
      return .finishCapture
    case .ignoredAlignmentFailed where update.matchFailureCount >= alignmentFailureStopThreshold:
      return .stopScrolling
    case .ignoredAlignmentFailed:
      return .retryCommit
    case .ignoredNoMovement:
      if update.likelyReachedBoundary, consecutiveNoMovementCount >= noMovementFinishThreshold {
        return .finishCapture
      }
      return .retryStep
    case .initialized, .appended:
      return .keepScrolling
    }
  }

  static func actionForMissingStitchUpdate(
    consecutiveFailureCount: Int
  ) -> ScrollingCaptureAutoScrollStitchAction {
    consecutiveFailureCount >= alignmentFailureStopThreshold ? .stopScrolling : .retryCommit
  }

  static func shouldTakeSmallerFollowUpStep(
    acceptedDeltaPixels: Int,
    expectedSignedDeltaPixels: Int?
  ) -> Bool {
    guard let expected = expectedSignedDeltaPixels.map(abs), expected > 24 else { return false }
    return acceptedDeltaPixels < max(18, expected / 2)
  }
}
