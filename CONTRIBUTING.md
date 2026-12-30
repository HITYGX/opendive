# Contributing to OpenDive

感谢你参与 OpenDive (Skydive Lite) 的开发与改进！

## 环境要求

- macOS 14.0+（推荐 Apple Silicon）
- Xcode Command Line Tools（Swift 5.10+）

## 本地构建

```sh
./build-app.sh
open ".build/Skydive Lite.app"
```

打包发布产物（`.dmg` / `.zip` / `SHA256SUMS.txt`）：

```sh
./scripts/package-release.sh 1.0.0
```

## 目录与架构规范

```text
Sources/SkydiveLite/
├── App/                  # 应用入口、菜单栏与状态协调（SkydiveLiteApp, AgentModel）
├── UI/
│   ├── Components/       # 通用设计系统控件（按钮、下拉、滑块、设置行）
│   ├── FloatingPanel/    # 常驻悬浮窗、全局快捷键与语音状态可视化
│   └── Settings/         # 设置窗口、配置模型与音色预览
├── Backend/
│   ├── Audio/            # 语音输入、TTS 播报与语音模型管理
│   ├── Automation/       # 拟人化鼠标/键盘执行、本地应用与快捷指令
│   ├── Capture/          # ScreenCaptureKit 截图与环形缓存
│   ├── Context/          # macOS Accessibility 控件树采集与定位
│   ├── Core/             # 公共协议、权限检查与动作校验
│   ├── Diagnostics/      # 执行轨迹日志（JSONL）
│   ├── Live/             # 实时语音/多模态会话
│   ├── Providers/        # OpenAI / Anthropic 兼容模型适配与 Prompt
│   ├── Safety/           # 风险分级、敏感字段拦截与确认策略
│   └── Session/          # 任务闭环会话与状态机
├── Persistence/          # 用户配置快照与 Keychain 访问
└── Resources/            # 应用图标与内置资源
```

## UI 与代码约定

- 保持简洁平铺的原生 macOS 视觉风格，深浅色模式均需良好对比度。
- 所有用户可见文本需支持简体中文与英文实时切换（通过 `t(zh, en)`）。
- 遵循 macOS 原生鼠标光标行为，不引入自定义光标覆盖层或强行改变系统光标可见性。
- 涉及屏幕自动化、安全策略或快捷键的改动，请在 PR 中写明手动测试步骤。

## 提交 PR 前检查

1. 运行 `./build-app.sh` 确保 Release 构建与签名通过且无新增错误。
2. 确认未提交 `.build/`、`dist/`、`output/`、`.DS_Store` 或任何 API Key / 本机日志。
3. 如新增配置项或改变行为，请同步更新 `README.md` / `README_EN.md`。

## 许可协议

向本仓库提交的代码贡献将视为同意在 [MIT + No Capture License (MITNC-1.1)](LICENSE) 下发布。
