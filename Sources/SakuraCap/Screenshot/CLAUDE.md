module: Sources/SakuraCap/Screenshot/
level: L2
parent: ../CLAUDE.md
members:
  CLAUDE.md: 模块成员与职责导航。
  InlineScreenshot.swift: 原地截图会话，协调冻结画面、工具栏及选色浮层。
  InlineScreenshotView.swift: 原地截图视图，组合标注画布和选区交互层。
  MCPStdioServer.swift: --mcp 模式的 stdio MCP 服务，处理 JSON-RPC 并把工具调用转发给应用内服务。
  MCPToolCatalog.swift: MCP 工具清单与 JSON Schema 的唯一定义处。
  ScreenshotController.swift: 单帧截图入口，将屏幕像素路由到标注和识别。
  ScreenshotMCPListener.swift: 本机 Unix socket，连接外部截图、录屏与视频剪辑 MCP 服务。
  ScreenshotMCPService.swift: 截图素材、文字定位、标注、PNG 导出、多目标录制控制与视频工作台导出命令。
  ScrollingCapture.swift: 滚动截图会话，采样、匹配并拼接连续图像。
  ScrollingCaptureHUD.swift: 滚动截图控制条，展示拼接高度与位移校准。
[PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
