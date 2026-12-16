# DSH Go (macOS 桌面远程主机版)

本目录将 DSH Go 打包为原生 macOS（Apple Silicon `arm64`）桌面应用，停用本地引擎，保留全部远程主机能力（SSH 直连 / DSH Remote 端到端加密中继与 WebRTC P2P / 角色卡酒馆 / 主题 / 终端 / 插件面板等）。

## 特点

- **无需完整 Xcode.app**：仅依赖 Flutter SDK（`3.47.7`）与 Apple CommandLineTools（`swift build` / `clang` / `codesign`）。
- **纯远程主机模式**：不注册 `dsh/runtime` 本地引擎通道，启动直接引导连接远程主机（SSH 或 DSH Remote）或使用酒馆；设置页隐藏移动端与本地引擎专属项。
- **macOS 原生适配**：
  - 支持标准 macOS 菜单栏与快捷键（`Cmd+Q/W/M/C/V/X/A/Z`）。
  - 自适应宽屏三栏布局（侧栏常驻 + 对话列 + 右侧详情面板）。
  - 凭据通过 `dsh/secrets` 保存至 `~/Library/Application Support/DSH Go/secrets.json`（`0600` 权限），避免本地自签构建触发 macOS Keychain 权限弹窗或 `-34018` 错误。
  - 原生集成 `webview_flutter_wkwebview`、`flutter_webrtc`、`file_picker`、`url_launcher`、`connectivity_plus`、`share_plus`、`shared_preferences`、`mobile_scanner`、`sqlite3` 等 macOS 插件。

## 重新构建

```bash
bash tooling/macos/build-macos.sh
```

常用环境变量：

- `DSH_SKIP_ASSEMBLE=1`：跳过 `flutter assemble`（仅修改 `app/macos/Runner/*.swift` 时可秒级重打包）。
- `DSH_MACOS_WEBRTC=0`：不链接 `flutter_webrtc`（DSH Remote 自动走 Noise IK + Relay WS）。

构建产物位于：

```text
app/build/macos/DSH Go.app
```
