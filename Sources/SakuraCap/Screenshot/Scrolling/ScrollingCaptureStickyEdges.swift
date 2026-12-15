/**
 * [INPUT]: 依赖 ScrollingCaptureLumaPlane（来自 ScrollingCaptureEdgeDimmingDetector）提供单通道亮度采样。
 * [OUTPUT]: 提供 ScrollingCaptureStickyEdges、ScrollingCaptureStaticSides、ScrollingCaptureStickyEdgeDetector、
 *           ScrollingCaptureStickyEdgeAccumulator 与 ScrollingCaptureExactSideTracker。
 * [POS]: 滚动截图的固定边缘检测器。同时利用像素等值与高频结构边缘持久性识别不透明及毛玻璃/半透明顶底栏，
 *        并用底角二维静止簇识别悬浮聊天球与回到顶部按钮，供 ScrollingCaptureStitcher 在对齐与切片时剔除。
 * [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
 */

import Foundation

struct ScrollingCaptureStickyEdges: Equatable {
  /// Heights in image pixels.
  var top: Int
  var bottom: Int

  static let none = ScrollingCaptureStickyEdges(top: 0, bottom: 0)

  init(top: Int, bottom: Int) {
    self.top = max(0, top)
    self.bottom = max(0, bottom)
  }
}

/// Judges each row by the share of its contrasty pixels that stayed put, rather
/// than asking whether the whole row is unchanged. Most chrome does not span
/// the width: a floating button sits in a margin with content scrolling past
/// beside it, so a whole-row test never sees it.
enum ScrollingCaptureStickyEdgeDetector {
  /// Luma difference below which a pixel counts as unchanged.
  static let sameRowTolerance = 6
  /// Share of a row's contrasty pixels that must stay put for the row to count
  /// as chrome. Well below a majority because chrome rarely spans the width;
  /// voting across frame pairs keeps coincidental matches out.
  static let chromeRowFraction = 0.4
  /// Contrast a sample needs along its row before it says anything. Flat
  /// background agrees at every offset and would make any row look frozen.
  static let contrastFloor = 12
  /// Contrasty samples a row needs before it can be judged at all.
  static let minimumContrastySamples = 6
  /// Non-chrome rows tolerated inside a band before it is considered finished,
  /// since chrome is not always one solid block.
  static let maximumGapRows = 48
  /// High-frequency gradient floor for translucent / vibrancy chrome edges.
  static let structuralEdgeFloor = 14
  /// Share of sharp structural edges along a row that must persist in sign and
  /// magnitude for a translucent navbar/footer row to count as chrome.
  static let structuralChromeFraction = 0.36
  /// Minimum sharp structural edge samples required before judging a row via
  /// structural persistence.
  static let minimumStructuralSamples = 6

  /// Estimate from one frame pair. Only meaningful when the two frames really
  /// moved: between frames that did not scroll, every row looks frozen.
  static func detect(
    previous: ScrollingCaptureLumaPlane,
    current: ScrollingCaptureLumaPlane,
    columnStart: Int = 0,
    columnEnd: Int? = nil,
    maximumFraction: Double = 0.3
  ) -> ScrollingCaptureStickyEdges {
    let samples = chromeRows(
      previous: previous,
      current: current,
      columnStart: columnStart,
      columnEnd: columnEnd,
      maximumFraction: maximumFraction
    )
    guard !samples.isEmpty else { return .none }
    var accumulator = ScrollingCaptureStickyEdgeAccumulator()
    for _ in 0..<ScrollingCaptureStickyEdgeAccumulator.minimumVotes {
      accumulator.add(samples)
    }
    return accumulator.edges(frameHeight: previous.height, maximumFraction: maximumFraction)
  }

  /// Verdict per row of the candidate top and bottom regions: true where the row
  /// looks like fixed chrome, false where it scrolled, and absent where it
  /// carries too little contrast to say.
  ///
  /// Rows are judged over `columnStart..<columnEnd`, which should leave out
  /// static side columns: a sidebar stays put in every row, and would push
  /// ordinary content rows toward the chrome threshold.
  static func chromeRows(
    previous: ScrollingCaptureLumaPlane,
    current: ScrollingCaptureLumaPlane,
    columnStart: Int = 0,
    columnEnd: Int? = nil,
    maximumFraction: Double = 0.3
  ) -> [Int: Bool] {
    guard previous.width == current.width, previous.height == current.height else { return [:] }

    let height = previous.height
    let firstColumn = max(0, columnStart)
    let lastColumn = min(previous.width, columnEnd ?? previous.width)
    let span = lastColumn - firstColumn
    guard span > minimumContrastySamples else { return [:] }
    let limit = Int(Double(height) * maximumFraction)
    let columnStep = max(1, span / 80)
    let edgeStep = max(1, span / 160)

    func isChrome(row: Int, isTopBand: Bool) -> Bool? {
      var contrasty = 0
      var stayed = 0
      for column in stride(from: firstColumn, to: lastColumn, by: columnStep) {
        let value = current.value(x: column, y: row)
        let neighbour = current.value(x: min(lastColumn - 1, column + columnStep), y: row)
        guard abs(value - neighbour) >= contrastFloor else { continue }
        contrasty += 1
        // The background side of a text edge often stays white while
        // its ink moves. Both endpoints must stay put to count as chrome.
        if abs(value - previous.value(x: column, y: row)) <= sameRowTolerance,
           abs(neighbour - previous.value(x: min(lastColumn - 1, column + columnStep), y: row)) <= sameRowTolerance {
          stayed += 1
        }
      }
      if contrasty >= minimumContrastySamples,
         Double(stayed) / Double(contrasty) >= chromeRowFraction {
        return true
      }

      // 毛玻璃 / Vibrancy 导航栏下方的背景滚动被模糊低通滤波后仍会改变绝对亮度，
      // 但前景文字、图标与底部分割细线的高频梯度在原坐标保持同号同幅。
      if let structural = isStructuralChromeRow(
        previous: previous,
        current: current,
        row: row,
        isTopBand: isTopBand,
        firstColumn: firstColumn,
        lastColumn: lastColumn,
        step: edgeStep
      ) {
        return structural
      }

      guard contrasty >= minimumContrastySamples else { return nil }
      return false
    }

    var samples: [Int: Bool] = [:]
    for row in 0..<limit {
      if let verdict = isChrome(row: row, isTopBand: true) { samples[row] = verdict }
      let mirrored = height - 1 - row
      if mirrored > row, let verdict = isChrome(row: mirrored, isTopBand: false) { samples[mirrored] = verdict }
    }

    for row in cornerFloatingWidgetRows(
      previous: previous,
      current: current,
      firstColumn: firstColumn,
      lastColumn: lastColumn,
      maximumFraction: maximumFraction
    ) {
      samples[row] = true
    }
    return samples
  }

  /// Evaluates high-frequency structural edge persistence along `row`.
  /// Inward vertical differences keep a header's bottom hairline (or footer's top
  /// hairline) inside the chrome band instead of straddling unblurred scrolling rows.
  private static func isStructuralChromeRow(
    previous: ScrollingCaptureLumaPlane,
    current: ScrollingCaptureLumaPlane,
    row: Int,
    isTopBand: Bool,
    firstColumn: Int,
    lastColumn: Int,
    step: Int
  ) -> Bool? {
    let height = current.height
    let inward1 = isTopBand ? max(0, row - 1) : min(height - 1, row + 1)
    let inward2 = isTopBand ? max(0, row - 2) : min(height - 1, row + 2)

    var edgeSamples = 0
    var stayed = 0
    var stayedWithVertical = 0

    for x in stride(from: firstColumn, to: lastColumn, by: step) {
      let xLeft1 = max(firstColumn, x - 1)
      let xRight1 = min(lastColumn - 1, x + 1)
      let xLeft2 = max(firstColumn, x - 2)
      let xRight2 = min(lastColumn - 1, x + 2)

      let dx1Curr = current.value(x: xRight1, y: row) - current.value(x: xLeft1, y: row)
      let dx2Curr = current.value(x: xRight2, y: row) - current.value(x: xLeft2, y: row)
      let useWideX = abs(dx2Curr) > abs(dx1Curr)
      let gxCurr = useWideX ? dx2Curr : dx1Curr
      let gxPrev = useWideX
        ? (previous.value(x: xRight2, y: row) - previous.value(x: xLeft2, y: row))
        : (previous.value(x: xRight1, y: row) - previous.value(x: xLeft1, y: row))

      let dy1Curr = inward1 != row ? (current.value(x: x, y: row) - current.value(x: x, y: inward1)) : 0
      let dy2Curr = inward2 != row ? (current.value(x: x, y: row) - current.value(x: x, y: inward2)) : 0
      let useWideY = abs(dy2Curr) > abs(dy1Curr)
      let gyCurr = useWideY ? dy2Curr : dy1Curr
      let gyPrev: Int
      if useWideY {
        gyPrev = inward2 != row ? (previous.value(x: x, y: row) - previous.value(x: x, y: inward2)) : 0
      } else {
        gyPrev = inward1 != row ? (previous.value(x: x, y: row) - previous.value(x: x, y: inward1)) : 0
      }

      let magCurr = max(abs(gxCurr), abs(gyCurr))
      let magPrev = max(abs(gxPrev), abs(gyPrev))
      guard max(magCurr, magPrev) >= structuralEdgeFloor else { continue }
      edgeSamples += 1

      guard magCurr >= 10, magPrev >= 10 else { continue }
      let sameDominantSign: Bool
      if abs(gxCurr) >= abs(gyCurr) {
        sameDominantSign = (gxCurr > 0 && gxPrev > 0) || (gxCurr < 0 && gxPrev < 0)
      } else {
        sameDominantSign = (gyCurr > 0 && gyPrev > 0) || (gyCurr < 0 && gyPrev < 0)
      }
      guard sameDominantSign else { continue }

      let tolX = max(10, abs(gxCurr) * 38 / 100)
      let tolY = max(10, abs(gyCurr) * 38 / 100)
      if abs(gxCurr - gxPrev) <= tolX, abs(gyCurr - gyPrev) <= tolY {
        stayed += 1
        if abs(gyCurr) >= 8 || abs(gyPrev) >= 8 {
          stayedWithVertical += 1
        }
      }
    }

    guard edgeSamples >= minimumStructuralSamples else { return nil }
    // 纯竖向分栏线（gy 全为 0）不算顶底导航栏，防止多栏边框在空白行误判。
    let has2DStructure = stayedWithVertical >= max(2, stayed / 5)
    return has2DStructure && Double(stayed) / Double(edgeSamples) >= structuralChromeFraction
  }

  /// Detects compact stationary 2D widgets anchored near the bottom-left or
  /// bottom-right corner (floating chat bubbles, back-to-top buttons, pills)
  /// that occupy far less than 40% of the viewport width and float above a gap
  /// of scrolling content. Returns `fabTop..<height` so the accumulator excludes
  /// the widget band from intermediate strips.
  private static func cornerFloatingWidgetRows(
    previous: ScrollingCaptureLumaPlane,
    current: ScrollingCaptureLumaPlane,
    firstColumn: Int,
    lastColumn: Int,
    maximumFraction: Double
  ) -> Range<Int> {
    let height = current.height
    let span = lastColumn - firstColumn
    guard span >= 80, height >= 120 else { return 0..<0 }
    let limit = Int(Double(height) * maximumFraction)
    guard limit >= 24 else { return 0..<0 }

    // 确认视口主体确实发生了滚动，避免完全未动的重复帧把角落内容当悬浮按钮。
    guard viewportHasScrollMovement(
      previous: previous,
      current: current,
      firstColumn: firstColumn,
      lastColumn: lastColumn
    ) else { return 0..<0 }

    let cornerWidth = min(span / 2, max(64, span * 30 / 100))
    let bottomZoneStart = max(0, height - limit)
    let maxBottomMargin = min(64, max(24, height / 6))
    let zones = [
      firstColumn..<(firstColumn + cornerWidth),
      (lastColumn - cornerWidth)..<lastColumn,
    ]

    var earliestWidgetTop: Int?
    for zone in zones where zone.count >= 24 {
      if let top = findCornerWidgetTop(
        previous: previous,
        current: current,
        xRange: zone,
        bottomZoneStart: bottomZoneStart,
        maxBottomMargin: maxBottomMargin
      ) {
        earliestWidgetTop = min(earliestWidgetTop ?? top, top)
      }
    }

    guard let top = earliestWidgetTop else { return 0..<0 }
    return top..<height
  }

  private static func viewportHasScrollMovement(
    previous: ScrollingCaptureLumaPlane,
    current: ScrollingCaptureLumaPlane,
    firstColumn: Int,
    lastColumn: Int
  ) -> Bool {
    let yStart = current.height / 6
    let yEnd = max(yStart + 1, current.height - current.height / 6)
    let xStep = max(1, (lastColumn - firstColumn) / 24)
    let yStep = max(1, (yEnd - yStart) / 24)
    var changed = 0
    for y in stride(from: yStart, to: yEnd, by: yStep) {
      for x in stride(from: firstColumn, to: lastColumn, by: xStep) {
        if abs(current.value(x: x, y: y) - previous.value(x: x, y: y)) > sameRowTolerance {
          changed += 1
          if changed >= 8 { return true }
        }
      }
    }
    return false
  }

  private static func findCornerWidgetTop(
    previous: ScrollingCaptureLumaPlane,
    current: ScrollingCaptureLumaPlane,
    xRange: Range<Int>,
    bottomZoneStart: Int,
    maxBottomMargin: Int
  ) -> Int? {
    let height = current.height
    let probeAbove = 28
    let scanStart = max(0, bottomZoneStart - probeAbove)
    let xStep = max(1, xRange.count / 64)

    struct RowSlice {
      let width: Int
      let verticalStayed: Int
    }

    func evaluateRow(_ y: Int) -> RowSlice? {
      struct Sample {
        let x: Int
        let stayed: Bool
        let moved: Bool
        let vertical: Bool
      }
      var rowSamples: [Sample] = []
      let yUp = max(0, y - 1)
      let yDown = min(height - 1, y + 1)

      for x in stride(from: xRange.lowerBound, to: xRange.upperBound, by: xStep) {
        let xL = max(xRange.lowerBound, x - 1)
        let xR = min(xRange.upperBound - 1, x + 1)
        let gxCurr = current.value(x: xR, y: y) - current.value(x: xL, y: y)
        let gxPrev = previous.value(x: xR, y: y) - previous.value(x: xL, y: y)
        let gyCurr = current.value(x: x, y: yDown) - current.value(x: x, y: yUp)
        let gyPrev = previous.value(x: x, y: yDown) - previous.value(x: x, y: yUp)

        let magCurr = max(abs(gxCurr), abs(gyCurr))
        let magPrev = max(abs(gxPrev), abs(gyPrev))
        let hasFeature = max(magCurr, magPrev) >= contrastFloor
        guard hasFeature else {
          rowSamples.append(Sample(x: x, stayed: false, moved: false, vertical: false))
          continue
        }

        let rawSame = abs(current.value(x: x, y: y) - previous.value(x: x, y: y)) <= sameRowTolerance
          && magCurr >= contrastFloor && magPrev >= contrastFloor
        let edgeSame: Bool = {
          guard magCurr >= 10, magPrev >= 10 else { return false }
          let signMatch = abs(gxCurr) >= abs(gyCurr)
            ? ((gxCurr > 0 && gxPrev > 0) || (gxCurr < 0 && gxPrev < 0))
            : ((gyCurr > 0 && gyPrev > 0) || (gyCurr < 0 && gyPrev < 0))
          guard signMatch else { return false }
          let tolX = max(10, abs(gxCurr) * 38 / 100)
          let tolY = max(10, abs(gyCurr) * 38 / 100)
          return abs(gxCurr - gxPrev) <= tolX && abs(gyCurr - gyPrev) <= tolY
        }()

        let isStayed = rawSame || edgeSame
        let hasVert = abs(gyCurr) >= 10 || abs(gyPrev) >= 10
        rowSamples.append(Sample(x: x, stayed: isStayed, moved: !isStayed, vertical: isStayed && hasVert))
      }

      // 连续 3 个以上移动特征点把滚动背景与悬浮按钮切开，防止按钮旁的滚动文字稀释簇得分。
      var bestSlice: RowSlice?
      var idx = 0
      while idx < rowSamples.count {
        var segEnd = idx
        var consecutiveMoved = 0
        while segEnd < rowSamples.count {
          if rowSamples[segEnd].moved {
            consecutiveMoved += 1
            if consecutiveMoved >= 3 { break }
          } else if rowSamples[segEnd].stayed {
            consecutiveMoved = 0
          }
          segEnd += 1
        }
        let sliceRange = idx..<segEnd
        if let firstStayed = sliceRange.first(where: { rowSamples[$0].stayed }),
           let lastStayed = sliceRange.last(where: { rowSamples[$0].stayed }) {
          let segWidth = rowSamples[lastStayed].x - rowSamples[firstStayed].x + xStep
          var stayedCount = 0
          var movedCount = 0
          var vertCount = 0
          for k in firstStayed...lastStayed {
            if rowSamples[k].stayed { stayedCount += 1 }
            if rowSamples[k].moved { movedCount += 1 }
            if rowSamples[k].vertical { vertCount += 1 }
          }
          if stayedCount >= 2,
             segWidth >= 14,
             Double(stayedCount) / Double(stayedCount + movedCount) >= 0.55 {
            if bestSlice == nil || segWidth > bestSlice!.width {
              bestSlice = RowSlice(width: segWidth, verticalStayed: vertCount)
            }
          }
        }
        idx = max(idx + 1, segEnd + 1)
      }
      return bestSlice
    }

    var slices: [Int: RowSlice] = [:]
    for y in scanStart..<height {
      if let slice = evaluateRow(y) { slices[y] = slice }
    }

    // 自底向上寻找靠近底边的连续二维静止块（容忍内部最多 6 行低对比间隙）。
    var bandBottom: Int?
    var bandTop: Int?
    var maxWidth = 0
    var totalVert = 0
    var gap = 0

    for y in stride(from: height - 1, through: bottomZoneStart, by: -1) {
      if let slice = slices[y] {
        if bandBottom == nil {
          guard height - 1 - y <= maxBottomMargin else { return nil }
          bandBottom = y + 1
        }
        bandTop = y
        maxWidth = max(maxWidth, slice.width)
        totalVert += slice.verticalStayed
        gap = 0
      } else if bandBottom != nil {
        gap += 1
        if gap > 6 { break }
      }
    }

    guard let top = bandTop, let bottom = bandBottom else { return nil }
    let bandHeight = bottom - top
    // 宽度与高度均须 >= 18px 且带竖向边缘，排除 12-15px 的滚动条轨道与纯竖线边框。
    guard bandHeight >= 18, maxWidth >= 18, totalVert >= 6 else { return nil }

    // 顶部必须与上方内容脱离，确认它是底角悬浮件而非贯穿全高的侧边栏。
    let checkAboveStart = max(0, top - probeAbove)
    let aboveSpan = top - checkAboveStart
    if aboveSpan >= 10 {
      let stationaryAbove = (checkAboveStart..<top).filter { slices[$0] != nil }.count
      guard stationaryAbove * 2 < aboveSpan else { return nil }
    }

    return top
  }

  /// Share of a column's contrasty pixels that must stay put for the column to
  /// count as static. Higher than the row threshold: a sidebar spans the whole
  /// content height, so a real one reads close to all of it.
  static let staticColumnFraction = 0.6
  /// Widest share of the frame either side band may claim. A window capture
  /// can hold a wide sidebar, but the scrolling area has to remain.
  static let maximumSideFraction = 0.45

  /// Single-pair estimate of static columns along the leading and trailing
  /// edges, judged over rows `rowStart..<rowEnd` so fixed header and footer
  /// rows do not make every column look frozen.
  static func detectSides(
    previous: ScrollingCaptureLumaPlane,
    current: ScrollingCaptureLumaPlane,
    rowStart: Int,
    rowEnd: Int
  ) -> ScrollingCaptureStaticSides {
    let samples = staticColumns(previous: previous, current: current, rowStart: rowStart, rowEnd: rowEnd)
    guard !samples.isEmpty else { return .none }
    var accumulator = ScrollingCaptureStickyEdgeAccumulator()
    for _ in 0..<ScrollingCaptureStickyEdgeAccumulator.minimumVotes {
      accumulator.add(samples)
    }
    return accumulator.sides(frameWidth: previous.width)
  }

  /// Verdict per column of the candidate leading and trailing regions: true
  /// where the column stayed put, false where it scrolled, and absent where it
  /// carries too little contrast to say.
  static func staticColumns(
    previous: ScrollingCaptureLumaPlane,
    current: ScrollingCaptureLumaPlane,
    rowStart: Int,
    rowEnd: Int
  ) -> [Int: Bool] {
    guard previous.width == current.width, previous.height == current.height else { return [:] }

    let width = previous.width
    let firstRow = max(0, rowStart)
    let lastRow = min(previous.height, rowEnd)
    guard lastRow - firstRow > minimumContrastySamples else { return [:] }
    let limit = Int(Double(width) * maximumSideFraction)
    let rowStep = max(1, (lastRow - firstRow) / 80)

    func isStatic(column: Int) -> Bool? {
      var contrasty = 0
      var stayed = 0
      for row in stride(from: firstRow, to: lastRow, by: rowStep) {
        let value = current.value(x: column, y: row)
        let neighbour = current.value(x: column, y: min(lastRow - 1, row + rowStep))
        guard abs(value - neighbour) >= contrastFloor else { continue }
        contrasty += 1
        if abs(value - previous.value(x: column, y: row)) <= sameRowTolerance,
           abs(neighbour - previous.value(x: column, y: min(lastRow - 1, row + rowStep))) <= sameRowTolerance {
          stayed += 1
        }
      }
      guard contrasty >= minimumContrastySamples else { return nil }
      return Double(stayed) / Double(contrasty) >= staticColumnFraction
    }

    var samples: [Int: Bool] = [:]
    for column in 0..<limit {
      if let verdict = isStatic(column: column) { samples[column] = verdict }
      let mirrored = width - 1 - column
      if mirrored > column, let verdict = isStatic(column: mirrored) { samples[mirrored] = verdict }
    }
    return samples
  }
}

/// Widths in image pixels of static columns along the leading and trailing
/// edges of a viewport, such as a window sidebar.
struct ScrollingCaptureStaticSides: Equatable {
  var leading: Int
  var trailing: Int

  static let none = ScrollingCaptureStaticSides(leading: 0, trailing: 0)

  init(leading: Int, trailing: Int) {
    self.leading = max(0, leading)
    self.trailing = max(0, trailing)
  }
}

/// Votes per row across many frame pairs. A single pair is a poor witness: a
/// link-status bar only shows while the pointer rests on a link, and pale rows
/// sometimes carry too little contrast to judge. Chrome is whatever stays put
/// over and over.
struct ScrollingCaptureStickyEdgeAccumulator {
  private var judged: [Int: Int] = [:]
  private var chrome: [Int: Int] = [:]
  private(set) var rounds = 0

  /// Pairs a row must be judged in before its votes are trusted.
  static let minimumVotes = 3
  /// Share of a row's judgements that must say chrome.
  static let chromeVoteFraction = 0.5
  /// Rows added to any detected band. The outer rows of chrome are shadow and
  /// antialiasing that rarely vote, so the measurement lands just inside it.
  static let bandMargin = 16
  /// Extra margin that scales with the band, since taller chrome carries a
  /// taller soft edge.
  static let bandMarginFraction = 0.25
  /// Rows or columns without a verdict that a band may span before it is
  /// considered finished. Chrome that is briefly too pale to judge stays in;
  /// a margin of blank page does not.
  static let maximumUnknownRun = 24

  /// Rows without a verdict that a top/bottom chrome band may span (e.g. smooth
  /// frosted-glass padding above Retina @2x navbar text).
  static let maximumEdgeUnknownRun = 36

  mutating func add(_ samples: [Int: Bool]) {
    guard !samples.isEmpty else { return }
    rounds += 1
    for (row, isChrome) in samples {
      judged[row, default: 0] += 1
      if isChrome { chrome[row, default: 0] += 1 }
    }
  }

  func edges(frameHeight: Int, maximumFraction: Double = 0.3) -> ScrollingCaptureStickyEdges {
    let bands = bandDepths(
      length: frameHeight,
      maximumFraction: maximumFraction,
      maximumTotalFraction: 0.5,
      maxUnknownRun: Self.maximumEdgeUnknownRun
    )
    return ScrollingCaptureStickyEdges(top: bands.leading, bottom: bands.trailing)
  }

  /// Static side columns the votes support, for votes cast by column.
  func sides(frameWidth: Int) -> ScrollingCaptureStaticSides {
    let bands = bandDepths(
      length: frameWidth,
      maximumFraction: ScrollingCaptureStickyEdgeDetector.maximumSideFraction,
      maximumTotalFraction: 0.7,
      maxUnknownRun: Self.maximumUnknownRun
    )
    return ScrollingCaptureStaticSides(leading: bands.leading, trailing: bands.trailing)
  }

  /// Band depths from both ends of the voted axis, or zero for both when they
  /// would claim more than `maximumTotalFraction` of it.
  private func bandDepths(
    length frameHeight: Int,
    maximumFraction: Double,
    maximumTotalFraction: Double,
    maxUnknownRun: Int
  ) -> (leading: Int, trailing: Int) {
    guard frameHeight > 0 else { return (0, 0) }
    let limit = Int(Double(frameHeight) * maximumFraction)

    func settled(_ row: Int) -> Bool? {
      guard let total = judged[row], total >= Self.minimumVotes else { return nil }
      return Double(chrome[row] ?? 0) / Double(total) >= Self.chromeVoteFraction
    }

    func bandDepth(_ rows: [Int]) -> Int {
      var depth = 0
      var gap = 0
      var unknown = 0
      for (index, row) in rows.enumerated() {
        switch settled(row) {
        case .some(true):
          depth = index + 1
          gap = 0
          unknown = 0
        case .some(false):
          gap += 1
          unknown = 0
          if gap > ScrollingCaptureStickyEdgeDetector.maximumGapRows { return depth }
        case .none:
          // A band has to be continuously supported. Blank rows and columns
          // carry no verdict, and skipping over them lets one fixed-looking
          // line far out in a margin drag the band across everything between:
          // a page with wide white margins was read as a sidebar taking 61% of
          // the frame, leaving almost nothing to align by.
          unknown += 1
          if unknown > maxUnknownRun { return depth }
        }
      }
      return depth
    }

    func padded(_ depth: Int) -> Int {
      guard depth > 0 else { return 0 }
      let margin = max(Self.bandMargin, Int(Double(depth) * Self.bandMarginFraction))
      return min(limit, depth + margin)
    }

    let top = padded(bandDepth(Array(0..<limit)))
    let bottom = padded(bandDepth((0..<limit).map { frameHeight - 1 - $0 }))
    guard Double(top + bottom) < Double(frameHeight) * maximumTotalFraction else { return (0, 0) }
    return (top, bottom)
  }
}

/// Column-exact tracker for static sidebars along the leading and trailing edges.
/// Unlike `ScrollingCaptureStickyEdgeAccumulator` (which pads inward for safe matching),
/// this measures the exact pixel boundary where stationary sidebar columns give way to
/// scrolling content, while ignoring blank white page margins.
struct ScrollingCaptureExactSideTracker {
  private var width = 0
  private var movedRounds: [Int] = []
  private var verticalContrastRounds: [Int] = []
  private var rightContrastRounds: [Int] = []
  private var leftContrastRounds: [Int] = []
  private(set) var rounds = 0

  mutating func observe(
    previous: ScrollingCaptureLumaPlane,
    current: ScrollingCaptureLumaPlane,
    rowStart: Int,
    rowEnd: Int
  ) {
    guard previous.width == current.width, previous.height == current.height else { return }
    let spanRows = rowEnd - rowStart
    guard spanRows >= 24, previous.width > 0 else { return }

    if width != previous.width {
      width = previous.width
      movedRounds = [Int](repeating: 0, count: width)
      verticalContrastRounds = [Int](repeating: 0, count: width)
      rightContrastRounds = [Int](repeating: 0, count: width)
      leftContrastRounds = [Int](repeating: 0, count: width)
      rounds = 0
    }

    rounds += 1
    let rowStep = max(1, spanRows / 96)
    let sampledRows = max(1, (spanRows + rowStep - 1) / rowStep)
    let movedThreshold = max(3, sampledRows / 20)

    for x in 0..<width {
      var changed = 0
      var vContrasty = 0
      var rContrasty = 0
      var lContrasty = 0
      let rightX = min(width - 1, x + 1)
      let leftX = max(0, x - 1)

      for row in stride(from: rowStart, to: rowEnd, by: rowStep) {
        let curr = current.value(x: x, y: row)
        let prev = previous.value(x: x, y: row)
        if abs(curr - prev) > 8 {
          changed += 1
        }
        let belowRow = min(rowEnd - 1, row + rowStep)
        if abs(curr - current.value(x: x, y: belowRow)) >= 12 {
          vContrasty += 1
        }
        if abs(curr - current.value(x: rightX, y: row)) >= 6 {
          rContrasty += 1
        }
        if abs(curr - current.value(x: leftX, y: row)) >= 6 {
          lContrasty += 1
        }
      }

      if changed >= movedThreshold { movedRounds[x] += 1 }
      if vContrasty >= 4 { verticalContrastRounds[x] += 1 }
      if rContrasty >= 4 { rightContrastRounds[x] += 1 }
      if lContrasty >= 4 { leftContrastRounds[x] += 1 }
    }
  }

  var exactLeadingWidth: Int {
    computedSides.leading
  }

  var exactTrailingWidth: Int {
    computedSides.trailing
  }

  private var computedSides: (leading: Int, trailing: Int) {
    guard rounds >= 1, width >= 120 else { return (0, 0) }
    let maxSide = Int(Double(width) * ScrollingCaptureStickyEdgeDetector.maximumSideFraction)

    var rawLeading = 0
    for x in 0..<maxSide {
      if movedRounds[x] >= 1 {
        rawLeading = x
        break
      }
    }
    func isLeadingContrast(_ x: Int, rawLeading: Int) -> Bool {
      if verticalContrastRounds[x] > 0 { return true }
      return x < rawLeading - 1 ? rightContrastRounds[x] > 0 : leftContrastRounds[x] > 0
    }
    var leading = 0
    if rawLeading >= 40,
       let lastContrastX = (0..<rawLeading).last(where: { isLeadingContrast($0, rawLeading: rawLeading) }) {
      let trimmed = lastContrastX + 1
      let contrastCount = (0..<trimmed).reduce(into: 0) { count, x in
        if isLeadingContrast(x, rawLeading: rawLeading) { count += 1 }
      }
      if trimmed >= 40 && contrastCount >= max(4, trimmed / 16) {
        leading = trimmed
      }
    }

    var rawTrailing = 0
    for offset in 0..<maxSide {
      let x = width - 1 - offset
      if movedRounds[x] >= 1 {
        rawTrailing = offset
        break
      }
    }
    func isTrailingContrast(_ x: Int, rawStart: Int) -> Bool {
      if verticalContrastRounds[x] > 0 { return true }
      return x > rawStart ? leftContrastRounds[x] > 0 : rightContrastRounds[x] > 0
    }
    var trailing = 0
    if rawTrailing >= 40 {
      let rawStart = width - rawTrailing
      if let firstContrastX = (rawStart..<width).first(where: { isTrailingContrast($0, rawStart: rawStart) }) {
        let trimmed = width - firstContrastX
        let contrastCount = (firstContrastX..<width).reduce(into: 0) { count, x in
          if isTrailingContrast(x, rawStart: rawStart) { count += 1 }
        }
        if trimmed >= 40 && contrastCount >= max(4, trimmed / 16) {
          trailing = trimmed
        }
      }
    }

    if leading + trailing >= Int(Double(width) * 0.65) {
      return (0, 0)
    }
    return (leading, trailing)
  }
}
