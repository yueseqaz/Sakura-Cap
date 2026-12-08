module: Sources/SakuraCap/Annotation/
level: L2
parent: ../CLAUDE.md
members:
  CLAUDE.md: 标注模块成员与界面职责分界。
  AnnotationModels.swift: 标注工具与 Lucide 图标映射、马赛克样式和标注数据。
  AnnotationCanvas.swift: 共用画布、像素坐标与撤销快照，合并连续选色手势。
  AnnotationCanvas+Drawing.swift: 画布渲染、标注叠加与图片导出。
  AnnotationCanvas+Interaction.swift: 标注命中与文本编辑，隔离标注和水印颜色。
  AnnotationEditor.swift: 独立图片窗口与文字水印模式；新截图置顶，本地图片普通层级。
  AnnotationEditorActions.swift: 两种截图界面共用的保存、复制与识别命令。
  PinnedImage.swift: 跨桌面的独立图片贴图与缩放。
  ScreenAnnotation.swift: 桌面透明画布与标注工具栏，共享选色浮层跟随覆盖层级。
[PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
