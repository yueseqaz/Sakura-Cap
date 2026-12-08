module: Sources/SakuraCap/Platform/
level: L2
parent: ../CLAUDE.md
members:
  CLAUDE.md: 模块成员与职责导航。
  DisplayCatalog.swift: 显示器目录，关联 ScreenCaptureKit 与 NSScreen。
  HotKeyManager.swift: 全局快捷键注册与动作分发，承载组合键模型。
  PermissionCenter.swift: 系统采集与辅助权限状态，提供授权及设置入口。
  RecordingTarget.swift: 录制目标几何入口，将采集区域转换为屏幕坐标。
  ScreenChangeMonitor.swift: 显示器热插拔通知桥接，向主线程发送变更。
  WindowPresentation.swift: 普通窗口注册、置顶与菜单恢复，承载图钉附件。
[PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
