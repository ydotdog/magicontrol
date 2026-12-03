# MagiControl

用一台 iPhone 远程控制你的 Mac 和其他 iPhone。界面参考了 Kumomado。

```
iPhone（MagiControl App） ──WebSocket──▶ Mac（MagiHost 菜单栏程序）
                                          ├─ 本机屏幕：ScreenCaptureKit 截屏 + CGEvent 注入鼠标键盘
                                          └─ 其他 iPhone：appium/WebDriverAgent（MJPEG 画面 + 触控/按键）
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

默认走局域网。不在一个网络时，两边都装 [Tailscale](https://tailscale.com)，MagiHost 会自动把 Tailscale 地址放进配对码，App 会依次尝试各个地址。

## 已知限制

- Mac 合盖或进入锁屏后无法控制。连接期间 MagiHost 会阻止系统睡眠。
- 被控 iPhone 设了锁屏密码时，无法远程解锁；WDA 启动时 iPhone 需要是解锁状态。
- 连接是 `ws://` + 随机配对码，没有 TLS，请只在可信局域网或 Tailscale 里使用。
- 远端画面是 JPEG 流：局域网里很流畅，跨网络时可以在 App 里调成“流畅”画质。

## 目录

- `host/`：MagiHost（Swift Package，macOS 14+）
- `ios/`：MagiControl App（SwiftUI，iOS 17+，用 xcodegen 生成工程）
- `vendor/WebDriverAgent`：appium/WebDriverAgent（子模块）
- `scripts/`：构建脚本

日志：`~/Library/Logs/MagiControl/host.log`、`~/Library/Application Support/MagiControl/wda-<UDID>.log`
