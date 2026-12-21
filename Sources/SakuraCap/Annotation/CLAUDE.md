module: Sources/SakuraCap/Annotation/
level: L2
parent: ../CLAUDE.md
members:
  CLAUDE.md: 标注模块成员与界面职责分界。
  AnnotationModels.swift: 标注工具与 Lucide 图标映射、马赛克样式、箭头/直线样式和标注数据。
  AnnotationCanvas.swift: 共用画布、像素坐标、文字/序号尺寸与撤销快照，合并连续选色手势。
  AnnotationCanvas+Drawing.swift: 画布渲染、标注叠加与图片导出。
  AnnotationCanvas+Interaction.swift: 标注命中与文本编辑，隔离标注和水印颜色。
  AnnotationEditor.swift: 独立图片窗口与文字水印模式；新截图置顶，本地图片普通层级。
  AnnotationEditorActions.swift: 两种截图界面共用的保存、复制、识别与一键脱敏命令。
  PinnedImage.swift: 跨桌面的独立图片贴图与缩放。
  MeasurementController.swift: 菜单栏「工具 → 测量」的独立测量浮层，冻结屏幕后直接进入卡尺/两点测距，不经过截图选区与工具栏。
  PixelCaliper.swift: 四向像素卡尺扫描算法与 RGBA 像素采样器，提供宽高、坐标与颜色取样。
  ScreenAnnotation.swift: 桌面透明画布与标注工具栏，共享选色浮层跟随覆盖层级。
[PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
