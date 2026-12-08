module: Sources/SakuraCap/Editor/Workbench/
level: L2
parent: ../CLAUDE.md
members:
  CLAUDE.md: 模块成员与职责导航。
  MediaEditorWindowPresenter.swift: 媒体编辑窗口呈现器，统一去重、快捷键与关闭确认。
  MiMoTTSService.swift: MiMo-V2.5-TTS HTTPS 适配，提供预置音色并验证 WAV 响应。
  WorkbenchDocument.swift: 工作台剪辑文档与时间映射，描述轨道和特效。
  WorkbenchInspectorViews.swift: 片段与文字水印属性面板，复用共享选色浮层。
  WorkbenchMedia.swift: 源媒体缩略图与音频峰值缓存。
  WorkbenchPreviewComponents.swift: 播放器与标注预览工具栏，连接共享选色器。
  WorkbenchSubtitles.swift: 字幕识别、字幕时间与 SRT 导出。
  WorkbenchTTS.swift: 系统与 MiMo 配音统一入口，提供试听、波形及合成缓存。
  WorkbenchTimelineCanvas+Drawing.swift: 时间轴画布绘制，呈现片段、音轨和特效图标。
  WorkbenchTimelineCanvas+Interaction.swift: 时间轴鼠标及拖拽交互，将手势映射为编辑命令。
  WorkbenchTimelineCanvas.swift: 时间轴画布几何与交互状态，供绘制及事件扩展共用。
  WorkbenchTimelineView.swift: 时间轴滚动容器与轨道标题，桥接 SwiftUI。
  WorkbenchView.swift: 工作台主布局，组合工具栏、预览、属性与时间轴。
  WorkbenchViewModel+Editing.swift: 剪辑编辑命令，按手势合并文字水印选色撤销。
  WorkbenchViewModel+Export.swift: 工作台导出流程，将剪辑文档写入目标媒体。
  WorkbenchViewModel+TTS.swift: 配音编排，连接设置、逐条合成与时间轴音轨。
  WorkbenchViewModel.swift: 工作台状态入口，协调文档、播放、预览与媒体加载。
  WorkbenchWindowController.swift: 视频工作台调用入口，委托统一窗口呈现器。
[PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
