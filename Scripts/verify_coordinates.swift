// 核心纯逻辑断言脚本（直接 import SakuraCapCore，不再复刻源码公式）
// 运行: bash Scripts/verify_coordinates.sh（CI 每次 push/PR 自动执行，见 .github/workflows/ci.yml）
import Foundation
import CoreGraphics
import SakuraCapCore

// ---- 断言工具 ----
var passed = 0
func check(_ condition: Bool, _ name: String) {
    precondition(condition, "❌ 未通过: \(name)")
    passed += 1
    print("✅ \(name)")
}
func equal(_ a: CGFloat, _ b: CGFloat, _ name: String) {
    check(abs(a - b) < 0.001, name)
}

// 1. CG(左上) → AppKit(左下)：y 翻转
let p = ScreenCoordinate.appKitPoint(fromCG: CGPoint(x: 100, y: 40), primaryHeight: 1000)
equal(p.x, 100, "CG→AppKit: x 不变")
equal(p.y, 960, "CG→AppKit: y = 主屏高 - y")

// 2. 往返一致
let original = CGPoint(x: 300, y: 250)
let roundTrip = ScreenCoordinate.appKitPoint(fromCG: CGPoint(x: original.x, y: 1000 - original.y), primaryHeight: 1000)
equal(roundTrip.x, original.x, "往返: x")
equal(roundTrip.y, original.y, "往返: y")

// 3. AppKit 屏幕本地矩形 → SCK sourceRect（顶边对齐翻转）
let rect = CGRect(x: 20, y: 300, width: 400, height: 200) // y=300 是底边、顶边在 500
let sck = ScreenCoordinate.sckSourceRect(fromAppKitLocalRect: rect, screenHeight: 800)
equal(sck.minX, 20, "AppKit→SCK: x 不变")
equal(sck.minY, 300, "AppKit→SCK: minY = 屏高 - maxY = 800-500")
equal(sck.width, 400, "AppKit→SCK: 宽不变")
equal(sck.height, 200, "AppKit→SCK: 高不变")

// 4. 全屏矩形应为恒等映射
let full = CGRect(x: 0, y: 0, width: 1440, height: 900)
let fullSCK = ScreenCoordinate.sckSourceRect(fromAppKitLocalRect: full, screenHeight: 900)
check(fullSCK == full, "全屏矩形恒等")

// 5. 贴顶边矩形 → SCK minY = 0
let topBar = CGRect(x: 0, y: 700, width: 100, height: 100) // 屏高 800，顶边 y=800
let topSCK = ScreenCoordinate.sckSourceRect(fromAppKitLocalRect: topBar, screenHeight: 800)
equal(topSCK.minY, 0, "贴顶边矩形 → SCK minY=0")
equal(topSCK.maxY, 100, "贴顶边矩形 → SCK maxY=100")

// 6. SCK → AppKit 本地矩形（与 sckSourceRect 互逆）
let roundTripRect = ScreenCoordinate.appKitLocalRect(fromSCKRect: sck, screenHeight: 800)
check(roundTripRect == rect, "SCK→AppKit 本地: 与 sckSourceRect 互逆")
let topAppKit = ScreenCoordinate.appKitLocalRect(fromSCKRect: CGRect(x: 0, y: 0, width: 100, height: 100), screenHeight: 800)
equal(topAppKit.minY, 700, "SCK 贴顶边 → AppKit 本地 minY = 屏高 - 高")

// 7. 长截图重叠匹配算法（ScrollingMatch）
let matchWidth = 4
let matchHeight = 120
var prev = [UInt8](repeating: 0, count: matchWidth * matchHeight)
for y in 0..<matchHeight {
    let val = UInt8((y * 17) % 251)
    for x in 0..<matchWidth { prev[y * matchWidth + x] = val }
}
var next = [UInt8](repeating: 0, count: matchWidth * matchHeight)
let expectedShift = 30
for y in 0..<matchHeight {
    let srcY = y + expectedShift
    let val: UInt8 = srcY < matchHeight ? prev[srcY * matchWidth] : UInt8(((srcY * 29) + 13) % 251)
    for x in 0..<matchWidth { next[y * matchWidth + x] = val }
}
let prevBlur = ScrollingMatch.blurVertical(prev, width: matchWidth, height: matchHeight)
let nextBlur = ScrollingMatch.blurVertical(next, width: matchWidth, height: matchHeight)
let match = ScrollingMatch.bestVerticalShift(prev: prevBlur, next: nextBlur, width: matchWidth, height: matchHeight)
check(abs(match.shift - expectedShift) <= 2, "ScrollingMatch 纵向位移匹配: got \(match.shift)")
check(ScrollingMatch.isReliable(match: match, height: matchHeight), "ScrollingMatch 判定稳定重叠")
let stillMatch = ScrollingMatch.bestVerticalShift(prev: prevBlur, next: prevBlur, width: matchWidth, height: matchHeight)
check(stillMatch.shift == 0, "ScrollingMatch 静止画面返回 shift=0")

// 8. Cask 解析与资源匹配（UpdatePackage）
let validCask = """
cask "sakura-cap" do
  version "3.1.5"
  sha256 "d28d107c2b096af38d6038069be8d957276d541a0d914acf6ba68f42a45f631d"
  url "https://github.com/yueseqaz/Sakura-Cap/releases/download/v#{version}/Sakura-Cap-#{version}.dmg"
end
"""
let parsedCask = UpdatePackage.caskRelease(validCask)
check(parsedCask?.version == "3.1.5" && parsedCask?.digest == "sha256:d28d107c2b096af38d6038069be8d957276d541a0d914acf6ba68f42a45f631d",
      "UpdatePackage 正确解析 Cask 版本与 sha256")
check(UpdatePackage.caskRelease("version \"bad\"") == nil, "UpdatePackage 拒绝非法 Cask")

print("\n共 \(passed) 项核心逻辑断言全部通过 ✅")
