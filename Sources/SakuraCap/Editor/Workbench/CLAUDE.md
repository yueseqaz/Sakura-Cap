module: Sources/SakuraCap/Editor/Workbench/
level: L2
parent: ../CLAUDE.md
members:
  CLAUDE.md: 模块成员与职责导航。
  MediaEditorWindowPresenter.swift: 媒体编辑窗口呈现器，统一去重、快捷键与关闭确认。
  MiMoTTSService.swift: MiMo-V2.5-TTS HTTPS 适配，提供预置音色并验证 WAV 响应。
  WorkbenchDocument.swift: 工作台剪辑文档与时间映射，描述轨道和特效。
  WorkbenchExportAudio.swift: 按时间轴音量设置将 MP4 的多条音轨混合为一条双声道音轨。
  WorkbenchInspectorViews.swift: 片段与文字水印属性面板，复用共享选色浮层。
  WorkbenchMCPExport.swift: 解码 MCP 剪辑请求，生成本机配音并导出 MP4、GIF、PNG 帧与 SRT。输出写入调用方的暂存目录。
  WorkbenchMCPJoin.swift: 拼接多个源视频的选定区间，适配方向与尺寸并保留各音轨。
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
interface:
  WorkbenchMCPExport.export(_:sourceURL:stagingDirectory:convertAnnotation:) 为 @MainActor async 导出入口；暂存目录须由调用方预先创建并独占，调用方负责消费后清理返回文件。
  WorkbenchMCPEdit JSON 字段：format、clips、lanes、gains、focus、annotations、watermark、subtitles、voiceover、frameTime、gifFPS、maxDimension。服务层负责解析素材 ID 及源路径。
  clip、focus、annotation 使用源时间，字幕、配音和 frameTime 使用剪辑后的时间。clips 的顺序决定成片顺序，可重复使用区间或省略区间。
  gains 以原始音轨 trackIndex 与源秒范围表达；导出自建混音按每个实际片段映射源时间，规避 WorkbenchDocument 重排映射的首匹配歧义。
[PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
