module: Scripts/
level: L2
parent: ../CLAUDE.md
members:
  CLAUDE.md: 构建辅助与回归脚本导航。
  capture_website.sh: 组装官网界面摄影应用并启动场景。
  capture_website.swift: 原生界面场景与官网截图导出。
  dmg_layout.py: 写入 Finder 安装窗口的布局与背景别名。
  dmg-requirements.txt: DMG 布局工具的 Python 依赖版本。
  generate_lucide_icons.py: 将官方 SVG 生成内嵌矢量 PDF 的 Swift 图标数据。
  reset_permissions.sh: 退出实例、只留一份 app、重置 TCC 授权并重新注册（重编译后验证前必跑）。
  lucide-requirements.txt: Lucide 矢量生成器的 Python 依赖版本。
  make_default_icon.swift: 绘制默认应用图标。
  package_dmg.sh: 将已签名应用组装为 DMG 并生成摘要。
  verify_chat_appearance.sh: 编译并运行聊天、外观、全屏与工作台回归。
  verify_chat_appearance.swift: 综合界面回归入口，断言窗口、聊天和媒体全屏。
  verify_color_palette.swift: 共享选色映射、最近色、连续撤销及水印模式布局断言。
  verify_coordinates.sh: 编译核心库并运行坐标回归。
  verify_coordinates.swift: 坐标、本地化、滚动匹配与更新元数据断言。
  verify_dmg.sh: 挂载并校验安装包、签名与更新流程。
  verify_hud_centering.sh: 录制 HUD 各状态居中回归（无需屏幕录制授权，CI 可跑）。
  verify_image_host.py: 本地 mock 服务回归 MinIO(S3) 与阿里云 OSS 上传请求及签名。
  verify_image_stitch.sh: 编译并运行中英文图片拼接回归。
  verify_image_stitch.swift: 拼接布局、导出与工具窗口断言。
  verify_inline_screenshot.sh: 编译并运行中英文截图、共享选色与水印回归。
  verify_inline_screenshot.swift: 截图选区、编辑、窗口置顶与会话生命周期断言。
  verify_localization.py: 核对源码文案、翻译键与格式占位符。
  verify_lucide_icons.py: 核对图标来源、资源、版本与原生调用入口。
  verify_mcp.py: MCP stdio 协议、工具清单与降级行为回归。
  verify_ocr.sh: 编译并运行文字识别回归。
  verify_ocr.swift: 文字识别结果与失败路径断言。
  verify_recording_start.sh: 录制首帧黑屏回归（需屏幕录制授权，不进 CI）。
  verify_scrolling.sh: 编译并运行长截图拼接回归。
  verify_scrolling.swift: 合成页面的长截图匹配与拼接断言。
  verify_tools.sh: 编译并运行中英日文图像转换与取色回归。
  verify_tools.swift: 图像编码、预估体积、队列撤销、导出状态与取色断言。
  verify_update_package.swift: 安装包选择、解包与更新校验断言。
  verify_website.py: 官网双语结构、链接与图片元数据校验。
  verify_window_presentation.sh: 编译并运行窗口呈现回归。
  verify_window_presentation.swift: 矢量绘制、状态着色、窗口层级与模态断言。
  verify_workbench.swift: 水印颜色手势、编码视频、MiMo 协议、设置隔离与 MCP 剪辑导出断言。
[PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
