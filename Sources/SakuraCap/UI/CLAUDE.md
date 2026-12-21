module: Sources/SakuraCap/UI/
level: L2
parent: ../CLAUDE.md
members:
  CLAUDE.md: 模块成员与职责导航。
  AudioHUD.swift: 录音悬浮条，订阅状态与计时，承载声源选择、开始、暂停和停止。
  ColorSelection.swift: sRGB 与 HSV 选色状态，持久化最近六色。
  ColorPaletteView.swift: 常用色、连续色板与色相条，发出颜色手势边界。
  ColorPickerButton.swift: 共享选色浮层入口，桥接 AppKit 与 SwiftUI。
  ColorPickerOverlay.swift: 全局取色覆盖层，采样显示器像素并复制 HEX。
  CountdownOverlay.swift: 录制倒计时覆盖层，在采集写入前呈现。
  FPSOverlay.swift: 录制帧率悬浮提示，订阅实时采集统计。
  GlassSurface.swift: 统一玻璃材质背板、完成层与 SwiftUI 背景，供 HUD、设置、翻译窗口与划词浮标复用。
  HotKeyRecorder.swift: 快捷键输入控件，采集组合键并写入设置。
  ImageConvertWindow.swift: 批量图片编码窗口，提供可撤销的队列、实时编码预览和导出反馈。
  ImageStitchWindow.swift: 图片拼接窗口，承载自由布局、吸附与导出。
  LucideIcon.swift: Lucide 原生适配层，提供模板图、着色与 SwiftUI 图标。
  LucideIconData.swift: Lucide 0.468.0 类型及内嵌矢量 PDF，来自官方 SVG。
  HUDChrome.swift: 长截图与录屏 HUD 共用的深色胶囊配色与药丸按钮。
  Motion.swift: AppKit 与 SwiftUI 共用动效，响应系统减弱动态效果设置。
  OnboardingPermissions.swift: 引导权限状态机与左右两栏权限视图。
  OnboardingWindow.swift: 开屏窗口、三拍入场动画、权限步骤与完成页。
  PermissionDragGuide.swift: 屏幕录制/辅助功能授权时的可拖拽引导浮窗。
  PanelView.swift: 设置主视图，组合导航、录制、权限及共享选色入口。
  PanelView+Services.swift: 翻译与 MiMo 设置，承载密钥、音色、风格和试听。
  PanelViewModel.swift: 设置视图模型，刷新权限并连接录制状态。
  RecordingHUD.swift: 录制控制条，承载准备状态、录制方式、帧率/分辨率、设备菜单与录制命令。
  RecordingModeHintOverlay.swift: 录制准备提示浮层，在未选定录制模式时显示屏幕提示词。
  RecordingFrameOverlay.swift: 录制目标边框提示，按会话目标框住被录屏幕/窗口且不进入采集。
  SelectionTextReader.swift: 划词取词与回填引擎，优先 AX 读取并受控兜底剪贴板。
  SelectionTranslationController.swift: 划词手势监听、玻璃悬浮译标与快捷键取词入口，复用现有翻译窗口。
  RegionSelection/: 录制区域、窗口和显示器的可视化选择层，含截图窗口吸附候选与上次选区记忆。
  SettingsAppearance.swift: 界面颜色令牌、控件样式与动态外观表面。
  StatusItemController.swift: 菜单栏入口，路由采集、编辑、设置和工具命令。
  TranslationWindow.swift: 翻译窗口，连接原文编辑与翻译服务。
  UpdateReleaseWindow.swift: 版本更新窗口，展示发布说明和安装动作。
[PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
