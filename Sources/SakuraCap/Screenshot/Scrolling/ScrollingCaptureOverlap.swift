//
//  ScrollingCaptureOverlap.swift
//  Rockshot
//
//  Fast pixel-space registration and seam selection for vertical scrolling.
//

import Foundation

enum ScrollingCaptureOverlap {
  /// For an integer scroll the suffix of the old viewport is a prefix of
  /// the new one. Find the longest such overlap in linear time, not just
  /// the most frequent line of text. Pinned pixels need not be unique.
  struct Registration {
    let delta: Int
    let top: Int
    let bottom: Int
  }

  static func exact(
    previous: ScrollingCaptureLumaPlane, current: ScrollingCaptureLumaPlane,
    columns: Range<Int>, minimum: Int
  ) -> Registration? {
    let h = previous.height
    guard h == current.height, h >= 48, columns.count >= 48 else { return nil }
    let strideX = max(1, columns.count / 192)
    func scan(_ plane: ScrollingCaptureLumaPlane) -> [UInt64] {
      var result = [UInt64](repeating: 0, count: h)
      for y in 0..<h {
        var signature: UInt64 = 0
        for x in stride(from: columns.lowerBound, to: columns.upperBound, by: strideX) {
          signature = signature &* 1_000_003 &+ UInt64(plane.value(x: x, y: y))
        }
        result[y] = signature
      }
      return result
    }
    let old = scan(previous), new = scan(current)
    guard old != new else { return nil }
    // Blank margins may extend the stationary run. Trim only for matching,
    // never use them to grow the footer in the assembled document.
    var top = 0, end = h
    while top < h / 3, old[top] == new[top] { top += 1 }
    while end > h - h / 3, old[end - 1] == new[end - 1] { end -= 1 }
    let count = end - top
    guard count >= 28 + minimum else { return nil }

    // KMP prefix lengths allow the same body line to appear anywhere
    // without voting a wrong, isolated copy into the result.
    var prefix = [Int](repeating: 0, count: count)
    var n = 0
    for i in 1..<count {
      while n > 0, new[top + i] != new[top + n] { n = prefix[n - 1] }
      if new[top + i] == new[top + n] { n += 1 }
      prefix[i] = n
    }
    n = 0
    for i in (top + minimum)..<end {
      while n > 0, old[i] != new[top + n] { n = prefix[n - 1] }
      if old[i] == new[top + n] { n += 1 }
    }
    guard n >= 10 else { return nil }
    let delta = count - n
    // Reclaim the matching white padding. Otherwise a blank edge can
    // consume most of a short overlap or inflate the estimated toolbar.
    while top > 0, old[top - 1 + delta] == new[top - 1] { top -= 1 }
    while end < h, old[end] == new[end - delta] { end += 1 }
    let overlap = (end - top) - delta
    guard overlap >= 28 else { return nil }
    let run = top..<(top + overlap)
    var moving = Set<UInt64>()
    for y in run where old[y] != new[y] { moving.insert(new[y]) }
    guard moving.count >= 6 else { return nil }

    // A list of identical rows can match at a dozen different offsets.
    // Check uniqueness of the *ordered run*, not of individual glyphs:
    // two repeated lines in sequence can still identify exactly one place.
    func hasAnotherCopy(_ page: [UInt64], expected: Int) -> Bool {
      guard let pivot = run.first(where: { moving.contains(new[$0]) }) else { return true }
      for start in top...(end - overlap) where start != expected {
        if page[start + pivot - top] != new[pivot] { continue }
        if page[start..<(start + overlap)].elementsEqual(new[run]) { return true }
      }
      return false
    }
    // A second copy *below* the new prefix cannot be the previous
    // viewport's suffix if the old page contains only one such sequence.
    // Require substantial detail for that exception. A repeated single
    // line or periodic table still needs uniqueness in both directions.
    guard prefix[n - 1] < max(10, n / 2),
          !hasAnotherCopy(old, expected: top + delta),
          (overlap >= 90 && moving.count >= 32) || !hasAnotherCopy(new, expected: top)
    else { return nil }
    return Registration(delta: delta, top: top, bottom: h - end)
  }

  private struct Vote {
    var count = 0
    var bands = 0
    var first = Int.max
    var last = 0
  }

  /// A key describes one short horizontal strip together with its vertical
  /// change. Ignore flat backgrounds and non-unique keys on *both* pages.
  /// No scroll event, animation velocity or previous delta enters this vote.
  private static func landmarks(
    _ plane: ScrollingCaptureLumaPlane, rows: Range<Int>, columns: Range<Int>, band: Int
  ) -> [UInt64: Int] {
    var result = [UInt64: Int](minimumCapacity: rows.count)
    let left = columns.lowerBound + columns.count * band / 8
    let right = columns.lowerBound + columns.count * (band + 1) / 8
    for y in rows.dropLast(2) {
      var key: UInt64 = 0
      var change = 0
      var low = 255, high = 0
      for sample in 0..<8 {
        let x = left + (right - left) * (2 * sample + 1) / 16
        let a = plane.value(x: x, y: y)
        let b = plane.value(x: x, y: y + 2)
        low = min(low, a)
        high = max(high, a)
        change += abs(a - b)
        key = key << 8 | UInt64((a & 240) | (b >> 4))
      }
      guard change >= 24, high - low >= 16 else { continue }
      if result.updateValue(y, forKey: key) != nil { result[key] = -1 }
    }
    return result
  }

  /// Votes include short reverse motion so an elastic rebound can be
  /// distinguished from a lost page. A zero or negative result never appends.
  static func displacement(
    previous: ScrollingCaptureLumaPlane, current: ScrollingCaptureLumaPlane,
    rows: Range<Int>, columns: Range<Int>, allowRebound: Bool
  ) -> Int? {
    guard rows.count >= 48, columns.count >= 64,
          previous.width == current.width, previous.height == current.height else { return nil }
    let rebound = allowRebound ? min(36, rows.count / 12) : 0
    let maximum = rows.count - 28
    var votes = [Vote](repeating: Vote(), count: maximum + rebound + 1)
    for band in 0..<8 {
      let index = landmarks(previous, rows: rows, columns: columns, band: band)
      guard !index.isEmpty else { continue }
      for (key, y) in landmarks(current, rows: rows, columns: columns, band: band) where y >= 0 {
        guard let old = index[key], old >= 0 else { continue }
        let dy = old - y
        guard dy >= -rebound, dy <= maximum, dy != 0 else { continue }
        let bin = dy + rebound
        votes[bin].count += 1
        votes[bin].bands |= 1 << band
        votes[bin].first = min(votes[bin].first, y)
        votes[bin].last = max(votes[bin].last, y)
      }
    }
    guard let best = votes.indices.max(by: { votes[$0].count < votes[$1].count }) else { return nil }
    let peak = votes[best]
    let delta = best - rebound
    if peak.count >= 10, peak.bands.nonzeroBitCount >= 3,
       peak.last - peak.first >= min(32, (rows.count - abs(delta)) / 3),
       !votes.indices.contains(where: { abs($0 - best) > 1 && votes[$0].count * 3 >= peak.count }) {
      let old = delta > 0 ? previous : current
      let new = delta > 0 ? current : previous
      if verified(previous: old, current: new, delta: abs(delta), rows: rows, columns: columns) {
        return delta
      }
    }

    // Sticky-edge estimation can expand to most of a stationary document.
    // Test the central viewport independently of the estimated chrome.
    let margin = previous.height / 10
    let inset = previous.width / 10
    if agreesAcrossTiles(previous: previous, current: current, delta: 0,
                         rows: margin..<(previous.height - margin),
                         columns: inset..<(previous.width - inset)) {
      return 0
    }
    return nil
  }

  /// Test textured pixels independently of the landmark sampling grid.
  /// Check both directions to detect content hidden by transient overlays.
  static func verified(
    previous: ScrollingCaptureLumaPlane, current: ScrollingCaptureLumaPlane,
    delta: Int, rows: Range<Int>, columns: Range<Int>
  ) -> Bool {
    for reverse in [false, true] {
      let verification = ScrollingCaptureGlobalMatcher.evaluateDenseOverlap(
        previous: previous, current: current, deltaY: delta, headerHeight: rows.lowerBound,
        footerHeight: previous.height - rows.upperBound, columnStart: columns.lowerBound,
        columnEnd: columns.upperBound, samplePrevious: reverse
      )
      if verification.movingTexturedSamples < 40 || verification.exactMatchRatio < 0.94
        || verification.meanAbsDiff > 5.0 {
        return agreesAcrossTiles(previous: previous, current: current, delta: delta,
                                 rows: rows, columns: columns)
      }
    }
    return true
  }

  /// A video or live badge can dominate a pixel average. Give each textured
  /// tile one vote and require support spread across the document. Blank
  /// backgrounds and fixed chrome cannot establish a movement on their own.
  private static func agreesAcrossTiles(
    previous: ScrollingCaptureLumaPlane, current: ScrollingCaptureLumaPlane,
    delta: Int, rows: Range<Int>, columns: Range<Int>
  ) -> Bool {
    let height = rows.count - delta
    guard height >= 64, columns.count >= 64 else { return false }
    let colCount = 6, rowCount = 6
    let dx = max(1, columns.count / 192), dy = max(1, height / 144)
    var eligible = 0, aligned = 0, rowMask = 0, columnMask = 0
    var agreement = 0
    for r in 0..<rowCount {
      let top = rows.lowerBound + height * r / rowCount
      let bottom = rows.lowerBound + height * (r + 1) / rowCount
      for c in 0..<colCount {
        let left = columns.lowerBound + columns.count * c / colCount
        let right = columns.lowerBound + columns.count * (c + 1) / colCount
        var textured = 0, similar = 0
        for y in stride(from: top, to: bottom - 1, by: dy) {
          for x in stride(from: left, to: right - 2, by: dx) {
            let a = previous.value(x: x, y: y + delta)
            let b = current.value(x: x, y: y)
            let u = previous.value(x: x + 2, y: y + delta + 1)
            let v = current.value(x: x + 2, y: y + 1)
            guard max(abs(a - u), abs(b - v)) >= 16 else { continue }
            if delta > 0,
               abs(previous.value(x: x, y: y) - b) <= 4,
               abs(current.value(x: x, y: y + delta) - a) <= 4 { continue }
            textured += 1
            if max(abs(a - b), abs(u - v)) <= 14 { similar += 1 }
          }
        }
        guard textured >= 8 else { continue }
        eligible += 1
        // A small overlay can straddle many tile boundaries. Keep partial
        // evidence from those tiles, but still require a spread of clean ones.
        agreement += 100 * similar / textured
        guard 10 * similar >= 9 * textured else { continue }
        aligned += 1
        rowMask |= 1 << r
        columnMask |= 1 << c
      }
    }
    return aligned >= 6 && aligned * 2 >= eligible && agreement >= 72 * eligible
      && rowMask.nonzeroBitCount >= 3 && columnMask.nonzeroBitCount >= 3
  }

  /// Return a cut in previous-frame coordinates. Sample a corridor instead of
  /// just the cut itself: moving badges and half-rendered glyphs spoil several
  /// adjacent rows. Keep native pixels on both sides, never cross-fade text.
  static func seam(
    previous: ScrollingCaptureLumaPlane, current: ScrollingCaptureLumaPlane, delta: Int,
    lower: Int, upper: Int, columns: Range<Int>
  ) -> Int {
    guard upper - lower >= 6, !columns.isEmpty, lower >= delta, upper <= previous.height else { return lower }
    let step = max(1, columns.count / 160)
    var errors = [Int](repeating: 0, count: upper - lower)
    for y in lower..<upper {
      var residual = 0, edge = 0
      for x in stride(from: columns.lowerBound, to: columns.upperBound, by: step) {
        let a = previous.value(x: x, y: y)
        let b = current.value(x: x, y: y - delta)
        residual += abs(a - b)
        if y > lower { edge += abs(a - previous.value(x: x, y: y - 1)) }
      }
      errors[y - lower] = residual * 16 + edge
    }
    var best = Int.max, cut = lower
    for i in 2..<(errors.count - 2) {
      let score = errors[i - 2] + errors[i - 1] + 2 * errors[i] + errors[i + 1] + errors[i + 2]
      let cost = score + abs(2 * i - errors.count)
      if cost < best { best = cost; cut = lower + i }
    }
    return cut
  }
}
