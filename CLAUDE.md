project: Sakura-Cap - macOS 菜单栏录屏、截图与媒体编辑工具
stack: Swift tools 5.9 + AppKit + SwiftUI + ScreenCaptureKit + libwebp 1.6.0 + Lucide 0.468.0
directory:
  Sources/: Swift 源码（2 个子目录：SakuraCap/、SakuraCapCore/）
  ThirdParty/: 静态编码器、矢量图标与移植版权（3 个子目录：libwebp/、lucide/、rockshot/）
  Resources/: 图标、安装背景与中英日本地化资源
  Config/: 应用标识模板与签名权限
  Scripts/: 构建辅助、原生界面回归与安装包校验
  MCP/: 截图、录屏与视频剪辑 MCP stdio 服务的接入说明（服务内置于应用）
  Casks/: Homebrew 分发元数据
  ReleaseNotes/: 各发布版本的说明
  docs/: GitHub Pages 双语官网与开发指南
  Website/: React 18.3.1 + Vite 6.4.5 的交互演示源站
  .github/: GitHub Actions 编译验证与版本发布
config:
  Package.swift: 应用、核心库与 WebP 静态库的目标定义
  build.sh: 本地化校验、release 编译、应用组装与签名
  run.sh: 本地构建与应用启动
  .github/workflows/ci.yml: 编译、安装包与界面回归入口
  .github/workflows/release.yml: 版本标签触发的 DMG 发布入口
