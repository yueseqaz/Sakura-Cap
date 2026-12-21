module: Sources/SakuraCap/Screenshot/
level: L2
parent: ../CLAUDE.md
members:
  CLAUDE.md: 模块成员与职责导航。
  InlineScreenshot.swift: 原地截图会话，协调冻结画面、工具栏、序号/箭头样式与选色浮层。
  InlineScreenshotView.swift: 原地截图视图，组合标注画布、悬停窗口吸附与可调整选区交互层。
  MCPStdioServer.swift: --mcp 模式的 stdio MCP 服务，处理 JSON-RPC 并把工具调用转发给应用内服务。
  MCPToolCatalog.swift: MCP 工具清单与 JSON Schema 的唯一定义处。
  ScreenshotController.swift: 单帧截图入口，将屏幕像素路由到标注和识别。
  ScreenshotMCPListener.swift: 本机 Unix socket，连接外部截图、录屏与视频剪辑 MCP 服务。
  ScreenshotMCPService.swift: 截图素材、文字定位、标注、PNG 导出、多目标录制控制与视频工作台导出命令。
  ScrollingCapture.swift: 滚动截图会话，编排实时帧流、手动持续提交与自动滚动闭环。
  Scrolling/: 滚动截图核心（移植自 Rockshot BSD-3-Clause）：拼接器、固定栏识别、全局/重叠匹配、偏移校验、帧环、提交队列与自动滚动控制器。
  ScrollingCaptureFrameSource.swift: 滚动截图区域 60fps ScreenCaptureKit 帧流。
  ScrollingCaptureHUD.swift: 滚动截图控制条，展示拼接状态与高度。
[PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
