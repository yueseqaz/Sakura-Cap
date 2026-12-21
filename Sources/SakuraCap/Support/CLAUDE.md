module: Sources/SakuraCap/Support/
level: L2
parent: ../CLAUDE.md
members:
  CLAUDE.md: 模块成员与职责导航。
  AppInfo.swift: 应用版本与仓库地址入口。
  AudioExtractTool.swift: 视频音轨提取入口，导出 m4a 并展示结果。
  CaptureDevices.swift: 麦克风与摄像头设备枚举。
  CompletionNotifier.swift: 录制完成通知及 Finder 定位动作。
  CoreImports.swift: SakuraCapCore 的应用目标导出桥接。
  FileName.swift: 文件名模板、重名序号和不覆盖写入。
  FocusMode.swift: 用户快捷指令与专注模式开关桥接。
  ImageHost.swift: 图床配置与上传，适配 S3/MinIO、阿里云 OSS、GitHub 和自定义接口。
  ImageHostProbe.swift: --image-host-probe 命令行上传探针，供本地 mock 服务回归。
  ModalAlert.swift: 模态确认入口，按文档或覆盖层选择呈现层级。
  OutputDirectoryPicker.swift: 录制、截图及导出的共享目录选择、验证与记忆。
  SoundCue.swift: 录制开始和结束提示音入口。
  Toast.swift: 短时提示窗口，支持状态图标、持续加载、等待详情更新与操作按钮。
  TranslationService.swift: 翻译服务配置及请求，供翻译和聊天共用。
  UpdateChecker.swift: GitHub 版本查询，驱动更新说明与安装入口。
  UpdateInstaller.swift: 更新安装会话，协调下载校验与应用替换。
  Watermark.swift: 图片与视频共用文字水印模型，提供单个及全屏位图渲染与 sRGB 转换。
[PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
