# MagiControl

用一台 iPhone 远程控制你的 Mac 和其他 iPhone。界面参考了 Kumomado。

```
iPhone（MagiControl App） ──WebSocket──▶ Mac（MagiHost 菜单栏程序）
                                          ├─ 本机屏幕：ScreenCaptureKit 采集 + 硬件视频编码 + CGEvent 注入鼠标键盘
                                          └─ 其他 iPhone：appium/WebDriverAgent（MJPEG 画面转视频流 + 触控/按键）
```

- **Mac**：实时画面，点击 / 右键 / 拖拽 / 双指滚动，触控板模式，键盘（支持中文输入法和组合键），常用快捷键
- **iPhone**：实时画面，点按 / 长按 / 滑动，Home、多任务、控制中心、通知、音量、锁屏，文字输入
- **密码填充**：在控制端 iPhone 上用 Apple 密码 / 1Password 自动填充，再把文字输入到远端
- 首页是电脑 / 手机两个标签页的卡片网格，带实时缩略图和 空闲 / 启动中 / 离线 状态

## 准备

- 一台装了 Xcode 26 的 Mac，并在 Xcode 里登录过开发者账号（本机要有 `Apple Development` 证书和一个通配描述文件 `iOS Team Provisioning Profile: *`）
- 被控的 iPhone：
  - 用数据线连 Mac 配对一次（信任这台电脑），之后用 Wi‑Fi 就行
  - 打开 **设置 › 隐私与安全性 › 开发者模式**
  - 打开 **设置 › 开发者 › 启用 UI 自动化**
- `brew install xcodegen`；有线连接还需要 `brew install libimobiledevice`（`iproxy`），只用 Wi‑Fi 可以不装

## 安装

```bash
git clone --recursive git@github.com:ydotdog/magicontrol.git && cd magicontrol

scripts/build-wda.sh        # 构建并签名 WebDriverAgent（一次即可）
scripts/build-host.sh       # 构建 MagiHost.app 并装到 ~/Applications
open ~/Applications/MagiHost.app

scripts/build-ios.sh "iPhone Air"   # 构建 App 并装到控制端 iPhone（参数是设备名或 UDID）
```

第一次运行 MagiHost，在 **系统设置 › 隐私与安全性** 里给它：
- **屏幕与系统录音**（看到 Mac 画面）
- **辅助功能**（控制鼠标键盘）

授权后在菜单栏退出 MagiHost 再重新打开。

## 配对

MagiHost 菜单栏 › **显示配对二维码**，用控制端 iPhone 的相机扫码，就会打开 MagiControl 自动添加这台 Mac。

## 远程使用

同一个局域网里直连。不在一个网络时，App 会自动改走内置的加密隧道（`link/`，基于 iroh）：能打洞就点对点直连，否则经公共中继转发，全程端到端加密，不需要账号，也不需要另装 VPN。连接时所有局域网地址同时尝试，隧道在后台一并建立，谁先通用谁。

## 画面传输

- 支持的 App 走**视频流**：HEVC（不支持时用 H.264），VideoToolbox 硬件低延迟编码，只在需要时发关键帧；App 端硬件解码后立即显示。
- 每一帧 App 都会回执。主机据此判断对方是否跟得上：跟不上就停发并降低码率，追上后从一个关键帧恢复，延迟不会越积越多。
- 被控 iPhone 的 MJPEG 画面由主机转成同样的视频流（原始 MJPEG 有 50–90 Mbps，转码后几 Mbps）。
- 旧版 App 或编码器不可用时自动退回 JPEG 流；首页缩略图一直是低频 JPEG。

## 已知限制

- Mac 合盖或进入锁屏后无法控制。连接期间 MagiHost 会阻止系统睡眠。
- 被控 iPhone 设了锁屏密码时，需要先在 App 里保存一次密码（存在这台 Mac 的钥匙串里），之后主机会自动解锁。
- 局域网连接是 `ws://` + 随机配对码，没有 TLS，请只在可信局域网里使用；跨网络走的隧道是加密的。

## 目录

- `host/`：MagiHost（Swift Package，macOS 14+）
- `ios/`：MagiControl App（SwiftUI，iOS 17+，用 xcodegen 生成工程）
- `vendor/WebDriverAgent`：appium/WebDriverAgent（子模块）
- `link/`：远程隧道（Rust + iroh，`link/build.sh` 生成两端用的静态库）
- `scripts/`：构建脚本

日志：`~/Library/Logs/MagiControl/host.log`、`~/Library/Application Support/MagiControl/wda-<UDID>.log`
