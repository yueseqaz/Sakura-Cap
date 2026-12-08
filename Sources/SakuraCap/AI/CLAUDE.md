module: Sources/SakuraCap/AI/
level: L2
parent: ../CLAUDE.md
members:
  CLAUDE.md: 模块成员与职责导航。
  AIChatClient.swift: 多模态聊天客户端，适配服务格式并解析流式响应。
  AIChatHistory.swift: 会话历史窗口，展示列表并复用聊天窗格。
  AIChatModels.swift: 会话、消息与附件持久层，写入本地聊天存储。
  AIChatWindow.swift: 聊天视图模型与窗格，协调附件、流式响应和重试。
  ChatScrollTracking.swift: 聊天滚动跟随状态，区分用户阅读和追踪最新消息。
  Markdown.swift: 聊天 Markdown 渲染器，输出 AppKit 富文本。
[PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
