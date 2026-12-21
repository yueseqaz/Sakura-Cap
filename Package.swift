// swift-tools-version:5.9
// [INPUT]: 依赖 Swift PackageDescription 与内置 libwebp 源码。
// [OUTPUT]: 定义 SakuraCap、SakuraCapCore 与 SakuraWebP 构建目标。
// [POS]: 仓库的 Swift 构建入口，供 build.sh 与回归脚本调用。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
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
            path: "Sources/SakuraCap",
            exclude: [
                "CLAUDE.md", "AI/CLAUDE.md", "Annotation/CLAUDE.md", "Audio/CLAUDE.md",
                "Camera/CLAUDE.md", "Editor/CLAUDE.md", "Editor/Workbench/CLAUDE.md",
                "Model/CLAUDE.md", "OCR/CLAUDE.md", "Platform/CLAUDE.md", "Screenshot/CLAUDE.md",
                "Support/CLAUDE.md", "UI/CLAUDE.md"
            ]
        )
        // 注：纯逻辑单测见 Scripts/verify_coordinates.sh（直接 import SakuraCapCore）。
        // 纯 CLT 工具链不含 XCTest，无法使用 testTarget，故用零依赖断言脚本替代。
    ]
)
