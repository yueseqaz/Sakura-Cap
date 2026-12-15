//
//  ScrollingCaptureGlobalMatcher.swift
//  Rockshot
//
//  [INPUT]: Accelerate (vDSP FFT), ScrollingCaptureLumaPlane (8-bit luma buffers)
//  [OUTPUT]: ScrollingCaptureGlobalMatcher (multi-strip FFT ZNCC global matcher + dense overlap verifier)
//  [POS]: Primary global downward-scroll matcher in ScrollingCapture. Finds exact overlap offsets across
//         repeating card grids and complex UIs without relying on noisy CGEvent delta priors.
//  [PROTOCOL]: Update this header on change, then check CLAUDE.md
//

import Accelerate
import Foundation

enum ScrollingCaptureGlobalMatcher {
  struct DenseVerification: Equatable {
    let deltaY: Int
    let meanAbsDiff: Double
    let exactMatchRatio: Double
    let movingTexturedSamples: Int
  }

  struct MatchResult: Equatable {
    let deltaY: Int
    let meanAbsDiff: Double
    let exactMatchRatio: Double
    let movingTexturedSamples: Int
    let runnerUpDiff: Double?
    let runnerUpNCC: Double?
    let isUniqueLock: Bool
    let nccScore: Double
  }

  private static let scrollbarGutterWidth = 14
  private static let localContrastFloor = 10
  private static let staticChromeTolerance = 4
  private static let exactSampleDiffLimit = 14

  static func findBestDownwardOffset(
    previous: ScrollingCaptureLumaPlane,
    current: ScrollingCaptureLumaPlane,
    headerHeight: Int,
    footerHeight: Int,
    columnStart: Int,
    columnEnd: Int,
    minDelta: Int,
    maxDelta: Int,
    extraCandidates: [Int] = []
  ) -> MatchResult? {
    guard previous.width == current.width, previous.height == current.height else { return nil }

    let contentBottom = previous.height - footerHeight
    let contentHeight = contentBottom - headerHeight
    guard contentHeight >= 48 else { return nil }
    guard minDelta >= 1, minDelta <= maxDelta, maxDelta <= contentHeight - 20 else { return nil }

    let rawSpan = columnEnd - columnStart
    let gutter = rawSpan > 220 ? scrollbarGutterWidth : 0
    let effectiveStart = max(0, columnStart)
    let effectiveEnd = min(previous.width, columnEnd - gutter)
    let effectiveWidth = effectiveEnd - effectiveStart
    guard effectiveWidth >= 32 else { return nil }

    let stripCount = min(16, max(4, effectiveWidth / 24))
    let stripWidth = max(1, effectiveWidth / stripCount)

    var prevMeanStrips = [[Float]](repeating: [Float](repeating: 0, count: contentHeight), count: stripCount)
    var currMeanStrips = [[Float]](repeating: [Float](repeating: 0, count: contentHeight), count: stripCount)
    var prevEdgeStrips = [[Float]](repeating: [Float](repeating: 0, count: contentHeight), count: stripCount)
    var currEdgeStrips = [[Float]](repeating: [Float](repeating: 0, count: contentHeight), count: stripCount)

    for s in 0..<stripCount {
      let sStart = effectiveStart + s * stripWidth
      let sEnd = (s == stripCount - 1) ? effectiveEnd : min(effectiveEnd, sStart + stripWidth)
      let colStep = max(1, (sEnd - sStart) / 8)

      for r in 0..<contentHeight {
        let y = headerHeight + r
        var pSum = 0
        var cSum = 0
        var pEdge = 0
        var cEdge = 0
        var count = 0

        for x in stride(from: sStart, to: sEnd, by: colStep) {
          let pv = previous.value(x: x, y: y)
          let cv = current.value(x: x, y: y)
          let nx = min(sEnd - 1, x + colStep)
          let pn = previous.value(x: nx, y: y)
          let cn = current.value(x: nx, y: y)
          pSum += pv
          cSum += cv
          pEdge += abs(pv - pn)
          cEdge += abs(cv - cn)
          count += 1
        }

        if count > 0 {
          let inv = 1.0 / Float(count)
          prevMeanStrips[s][r] = Float(pSum) * inv
          currMeanStrips[s][r] = Float(cSum) * inv
          prevEdgeStrips[s][r] = Float(pEdge) * inv
          currEdgeStrips[s][r] = Float(cEdge) * inv
        }
      }
    }

    let minFFTLength = 2 * contentHeight
    var fftLen = 1
    var log2n: vDSP_Length = 0
    while fftLen < minFFTLength {
      fftLen <<= 1
      log2n += 1
    }

    guard let fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
      return nil
    }
    defer { vDSP_destroy_fftsetup(fftSetup) }

    var combinedZNCC = [Double](repeating: 0, count: maxDelta + 1)
    var activeSignals = 0
    var pRe = [Float](repeating: 0, count: fftLen)
    var pIm = [Float](repeating: 0, count: fftLen)
    var cRe = [Float](repeating: 0, count: fftLen)
    var cIm = [Float](repeating: 0, count: fftLen)
    var oRe = [Float](repeating: 0, count: fftLen)
    var oIm = [Float](repeating: 0, count: fftLen)
    let invFFT = 1.0 / Float(fftLen)

    func accumulateSignalPair(prevSig: [Float], currSig: [Float]) {
      guard hasSignalVariance(prevSig), hasSignalVariance(currSig) else { return }

      var pSum = [Double](repeating: 0, count: contentHeight + 1)
      var pSq = [Double](repeating: 0, count: contentHeight + 1)
      var cSum = [Double](repeating: 0, count: contentHeight + 1)
      var cSq = [Double](repeating: 0, count: contentHeight + 1)

      for i in 0..<contentHeight {
        let pv = Double(prevSig[i])
        let cv = Double(currSig[i])
        pSum[i + 1] = pSum[i] + pv
        pSq[i + 1] = pSq[i] + pv * pv
        cSum[i + 1] = cSum[i] + cv
        cSq[i + 1] = cSq[i] + cv * cv
      }

      pRe.withUnsafeMutableBufferPointer { pR in
        pIm.withUnsafeMutableBufferPointer { pI in
          cRe.withUnsafeMutableBufferPointer { cR in
            cIm.withUnsafeMutableBufferPointer { cI in
              oRe.withUnsafeMutableBufferPointer { oR in
                oIm.withUnsafeMutableBufferPointer { oI in
                  guard
                    let pRBase = pR.baseAddress,
                    let pIBase = pI.baseAddress,
                    let cRBase = cR.baseAddress,
                    let cIBase = cI.baseAddress,
                    let oRBase = oR.baseAddress,
                    let oIBase = oI.baseAddress
                  else { return }

                  pRBase.update(repeating: 0, count: fftLen)
                  pIBase.update(repeating: 0, count: fftLen)
                  cRBase.update(repeating: 0, count: fftLen)
                  cIBase.update(repeating: 0, count: fftLen)

                  prevSig.withUnsafeBufferPointer { src in
                    if let base = src.baseAddress {
                      pRBase.update(from: base, count: contentHeight)
                    }
                  }
                  currSig.withUnsafeBufferPointer { src in
                    if let base = src.baseAddress {
                      cRBase.update(from: base, count: contentHeight)
                    }
                  }

                  var splitP = DSPSplitComplex(realp: pRBase, imagp: pIBase)
                  var splitC = DSPSplitComplex(realp: cRBase, imagp: cIBase)
                  var splitO = DSPSplitComplex(realp: oRBase, imagp: oIBase)

                  vDSP_fft_zip(fftSetup, &splitP, 1, log2n, FFTDirection(FFT_FORWARD))
                  vDSP_fft_zip(fftSetup, &splitC, 1, log2n, FFTDirection(FFT_FORWARD))
                  // conj(C) * P -> inverse FFT yields R[lag] = sum_{r} prev[r + lag] * curr[r]
                  vDSP_zvmul(&splitC, 1, &splitP, 1, &splitO, 1, vDSP_Length(fftLen), -1)
                  vDSP_fft_zip(fftSetup, &splitO, 1, log2n, FFTDirection(FFT_INVERSE))
                }
              }
            }
          }
        }
      }

      for lag in minDelta...maxDelta {
        let n = Double(contentHeight - lag)
        guard n > 1 else { continue }
        let sumP = pSum[contentHeight] - pSum[lag]
        let sqP = pSq[contentHeight] - pSq[lag]
        let sumC = cSum[contentHeight - lag]
        let sqC = cSq[contentHeight - lag]
        let varP = max(0, sqP - (sumP * sumP) / n)
        let varC = max(0, sqC - (sumC * sumC) / n)
        let denom = sqrt(varP * varC)
        guard denom > 1e-3 else { continue }

        let rawCorr = Double(oRe[lag] * invFFT)
        let zncc = (rawCorr - (sumP * sumC) / n) / denom
        combinedZNCC[lag] += max(-1.0, min(1.0, zncc))
      }

      activeSignals += 1
    }

    for s in 0..<stripCount {
      accumulateSignalPair(prevSig: prevMeanStrips[s], currSig: currMeanStrips[s])
      accumulateSignalPair(prevSig: prevEdgeStrips[s], currSig: currEdgeStrips[s])
    }

    guard activeSignals > 0 else { return nil }

    let sortedLags = (minDelta...maxDelta).sorted { combinedZNCC[$0] > combinedZNCC[$1] }
    var candidateSeeds: [Int] = []
    for lag in sortedLags {
      if candidateSeeds.allSatisfy({ abs($0 - lag) >= 16 }) {
        candidateSeeds.append(lag)
        if candidateSeeds.count >= 6 { break }
      }
    }

    for extra in extraCandidates {
      let clamped = min(maxDelta, max(minDelta, extra))
      if !candidateSeeds.contains(clamped) {
        candidateSeeds.append(clamped)
      }
    }

    guard !candidateSeeds.isEmpty else { return nil }

    var refined: [DenseVerification] = []
    var seenRefined = Set<Int>()
    for seed in candidateSeeds {
      let rStart = max(minDelta, seed - 3)
      let rEnd = min(maxDelta, seed + 3)
      var bestLocal: DenseVerification?
      for lag in rStart...rEnd {
        let eval = evaluateDenseOverlap(
          previous: previous,
          current: current,
          deltaY: lag,
          headerHeight: headerHeight,
          footerHeight: footerHeight,
          columnStart: effectiveStart,
          columnEnd: effectiveEnd
        )
        if let currentBest = bestLocal {
          if isBetter(eval, than: currentBest) {
            bestLocal = eval
          }
        } else {
          bestLocal = eval
        }
      }
      if let bestLocal, seenRefined.insert(bestLocal.deltaY).inserted {
        refined.append(bestLocal)
      }
    }

    guard let best = refined.min(by: { isBetter($0, than: $1) }) else { return nil }

    let runnerUp = refined
      .filter { abs($0.deltaY - best.deltaY) >= 16 }
      .min(by: { isBetter($0, than: $1) })

    let runnerUpSeparated = runnerUp.map {
      $0.meanAbsDiff >= max(best.meanAbsDiff * 1.8, best.meanAbsDiff + 4.5)
    } ?? true

    let isUniqueLock =
      best.movingTexturedSamples >= 32
      && best.meanAbsDiff <= 6.5
      && best.exactMatchRatio >= 0.82
      && runnerUpSeparated

    let nccScore = combinedZNCC[best.deltaY] / Double(activeSignals)
    let runnerUpNCC = refined
      .filter { abs($0.deltaY - best.deltaY) >= 16 }
      .map { combinedZNCC[$0.deltaY] / Double(activeSignals) }
      .max()

    return MatchResult(
      deltaY: best.deltaY,
      meanAbsDiff: best.meanAbsDiff,
      exactMatchRatio: best.exactMatchRatio,
      movingTexturedSamples: best.movingTexturedSamples,
      runnerUpDiff: runnerUp?.meanAbsDiff,
      runnerUpNCC: runnerUpNCC,
      isUniqueLock: isUniqueLock,
      nccScore: nccScore
    )
  }

  static func evaluateDenseOverlap(
    previous: ScrollingCaptureLumaPlane,
    current: ScrollingCaptureLumaPlane,
    deltaY: Int,
    headerHeight: Int,
    footerHeight: Int,
    columnStart: Int,
    columnEnd: Int,
    samplePrevious: Bool = false
  ) -> DenseVerification {
    let contentBottom = previous.height - footerHeight
    let overlapHeight = contentBottom - headerHeight - deltaY
    let widthSpan = columnEnd - columnStart
    guard overlapHeight >= 16, widthSpan >= 16 else {
      return DenseVerification(deltaY: deltaY, meanAbsDiff: 255, exactMatchRatio: 0, movingTexturedSamples: 0)
    }

    let rowStep = max(1, overlapHeight / 96)
    let colStep = max(1, widthSpan / 64)

    var samples = 0
    var exactMatches = 0
    var totalDiff = 0.0

    let texture = samplePrevious ? previous : current
    let stationary = samplePrevious ? current : previous
    for y in stride(from: headerHeight, to: headerHeight + overlapHeight, by: rowStep) {
      let row = samplePrevious ? y + deltaY : y
      let rowAbove = max(headerHeight, row - 1)
      let rowBelow = min(contentBottom - 1, row + 2)
      for x in stride(from: columnStart, to: columnEnd, by: colStep) {
        let value = texture.value(x: x, y: row)
        let rightX = min(columnEnd - 1, x + colStep)
        let hContrast = abs(value - texture.value(x: rightX, y: row))
        let vContrast = abs(value - texture.value(x: x, y: rowAbove))
        guard max(hContrast, vContrast) >= localContrastFloor else { continue }

        // A stationary neighbourhood is chrome, not evidence of motion.
        let right2X = min(columnEnd - 1, x + 2)
        if abs(value - stationary.value(x: x, y: row)) <= staticChromeTolerance,
           abs(texture.value(x: right2X, y: row) - stationary.value(x: right2X, y: row)) <= staticChromeTolerance,
           abs(texture.value(x: x, y: rowBelow) - stationary.value(x: x, y: rowBelow)) <= staticChromeTolerance {
          continue
        }
        let diff = abs(current.value(x: x, y: y) - previous.value(x: x, y: y + deltaY))
        totalDiff += Double(diff)
        if diff <= exactSampleDiffLimit {
          exactMatches += 1
        }
        samples += 1
      }
    }

    return DenseVerification(
      deltaY: deltaY,
      meanAbsDiff: samples > 0 ? totalDiff / Double(samples) : 255,
      exactMatchRatio: samples > 0 ? Double(exactMatches) / Double(samples) : 0,
      movingTexturedSamples: samples
    )
  }

  private static func hasSignalVariance(_ signal: [Float]) -> Bool {
    guard let first = signal.first else { return false }
    var sum = 0.0
    var sq = 0.0
    var differs = false
    for value in signal {
      if value != first { differs = true }
      let d = Double(value)
      sum += d
      sq += d * d
    }
    guard differs, !signal.isEmpty else { return false }
    let n = Double(signal.count)
    let variance = (sq / n) - (sum / n) * (sum / n)
    return variance >= 1.0
  }

  private static func isBetter(_ lhs: DenseVerification, than rhs: DenseVerification) -> Bool {
    if lhs.movingTexturedSamples < 16 && rhs.movingTexturedSamples >= 16 { return false }
    if lhs.movingTexturedSamples >= 16 && rhs.movingTexturedSamples < 16 { return true }
    if abs(lhs.meanAbsDiff - rhs.meanAbsDiff) > 0.25 {
      return lhs.meanAbsDiff < rhs.meanAbsDiff
    }
    if abs(lhs.exactMatchRatio - rhs.exactMatchRatio) > 0.005 {
      return lhs.exactMatchRatio > rhs.exactMatchRatio
    }
    return lhs.movingTexturedSamples > rhs.movingTexturedSamples
  }
}
