// swift-tools-version:5.9
import PackageDescription

// Sakura-Cap：系统框架 + 静态链接的内置 libwebp，不依赖用户安装命令行工具。
let package = Package(
    name: "SakuraCap",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "SakuraCap", targets: ["SakuraCap"]),
        .library(name: "SakuraCapCore", targets: ["SakuraCapCore"]),
        .library(name: "SakuraWebP", type: .static, targets: ["CWebP"])
    ],
    targets: [
        .target(
            name: "CWebP",
            path: "ThirdParty/libwebp",
            exclude: ["COPYING", "PATENTS", "AUTHORS", "README.sakura.md"],
            sources: ["src/dec", "src/dsp", "src/enc", "src/utils", "sharpyuv"],
            publicHeadersPath: "include",
            cSettings: [.headerSearchPath("."), .define("WEBP_USE_THREAD")]
        ),
        .target(
            name: "SakuraCapCore",
            dependencies: ["CWebP"],
            path: "Sources/SakuraCapCore"
        ),
        .executableTarget(
            name: "SakuraCap",
            dependencies: ["CWebP", "SakuraCapCore"],
            path: "Sources/SakuraCap"
        )
        // 注：纯逻辑单测见 Scripts/verify_coordinates.sh（直接 import SakuraCapCore）。
        // 纯 CLT 工具链不含 XCTest，无法使用 testTarget，故用零依赖断言脚本替代。
    ]
)
