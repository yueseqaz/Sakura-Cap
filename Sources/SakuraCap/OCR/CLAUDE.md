module: Sources/SakuraCap/OCR/
level: L2
parent: ../CLAUDE.md
members:
  CLAUDE.md: OCR 模块成员与职责导航。
  OCR.swift: 离线文字识别入口、切片调度、结果去重与 Live Text 兜底。
  OCRImagePreprocessor.swift: 小图放大补边、长图补边与重叠条带切片及坐标回映。
  OCRTextFormatter.swift: 段落合并、保留换行、精确/代码缩进与表格 Markdown/TSV。
  OCRWorker.swift: 常驻短空闲 OCR worker 的管道通信、失败重建与预热退出。
  OCRWorkerProtocol.swift: 主进程与 worker 之间的二进制帧协议与超时读写。
  Barcode.swift: 多码识别、归一化边界、链接判定与 Wi-Fi 二维码解析。
  OCRSensitiveDetector.swift: 原图/增强图并集的邮箱、手机号、银行卡与 API Key 检测。
  OCRResultWindow.swift: 展示策略、等待秒数提示、玻璃双栏结果窗口、二维码气泡与 Live Text 图像视图。
[PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
