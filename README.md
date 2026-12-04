# MagiControl

用一台 iPhone 远程控制你的 Mac、其他 iPhone 和安卓手机，也可以让 AI 替你操作。界面参考了 Kumomado。

介绍和使用说明：<https://magicontrol.y.dog>

```
iPhone（MagiControl App） ──WebSocket──▶ Mac（MagiHost 菜单栏程序）
                                          ├─ 本机屏幕：ScreenCaptureKit 采集 + 硬件视频编码 + CGEvent 注入鼠标键盘
                                          ├─ 其他 iPhone：appium/WebDriverAgent（MJPEG 画面转视频流 + 触控/按键）
                                          └─ 安卓手机：adb + scrcpy 服务端（H.264 画面转视频流 + 实时触控/按键）
```

- **Mac**：实时画面，点击 / 右键 / 拖拽 / 双指滚动，触控板模式，键盘（支持中文输入法和组合键），常用快捷键
- **iPhone**：实时画面，点按 / 长按 / 滑动，Home、多任务、控制中心、通知、音量、锁屏，文字输入
- **安卓**：实时画面，手指怎么动手机就怎么动（点、长按、拖、甩、边缘返回手势都是手机自己的手势），返回 / 主页 / 多任务、快捷设置、通知、音量、锁屏、解锁，文字输入（含中文）；**折叠屏可以在 App 里切换折叠（外屏）/ 展开（内屏）**，画面比例跟着变
- **密码填充**：在控制端 iPhone 上用 Apple 密码 / 1Password 自动填充，再把文字输入到远端
- 首页是电脑 / 手机两个标签页的卡片网格，带实时缩略图和 空闲 / 启动中 / 离线 状态

## 准备

- 一台 Mac（macOS 14+，Apple 芯片或 Intel），装了 Xcode 并在 Xcode › 设置 › 账户 里登录过 Apple ID（本机要有 `Apple Development` 证书）。只装主机、不装 iPhone App 的话有命令行工具就够
- Rust（`curl https://sh.rustup.rs -sSf | sh`），加密隧道和 magi-mcp 用它构建
- 控制**其他 iPhone** 需要付费开发者账号（要用通配描述文件 `iOS Team Provisioning Profile: *` 给 WebDriverAgent 签名）；控制 Mac、安卓和 AI 接入不需要。用免费 Apple ID 装 App 时要换成自己的 Bundle ID：`APP_BUNDLE_ID=你的.id scripts/build-ios.sh …`
- 被控的 iPhone：
  - 用数据线连 Mac 配对一次（信任这台电脑），之后用 Wi‑Fi 就行
  - 打开 **设置 › 隐私与安全性 › 开发者模式**
  - 打开 **设置 › 开发者 › 启用 UI 自动化**
- 被控的安卓手机（可选）：
  - `brew install android-platform-tools`（提供 `adb`）
  - 手机上打开 **开发者选项 › USB 调试**，用数据线连 Mac，在手机弹窗里点“允许”（勾选始终允许）
  - 手机上不用装任何东西。连过一次线后主机会顺手打开 adb 的 Wi‑Fi 模式，之后同一个 Wi‑Fi 下拔线也能控制（手机重启后需要再插一次线；不想要可在 `config.json` 里设 `"androidWifi": false`）
- `brew install xcodegen`；有线连接还需要 `brew install libimobiledevice`（`iproxy`），只用 Wi‑Fi 可以不装

## 安装

```bash
git clone --recursive https://github.com/ydotdog/magicontrol.git && cd magicontrol
./scripts/install.sh "iPhone Air"     # 参数是控制端 iPhone 的设备名或 UDID；只装主机就不带参数
```

`install.sh` 先检查缺什么并告诉你怎么补（`CHECK_ONLY=1` 只检查），然后依次构建安装全部组件。也可以分开执行：

```bash
scripts/build-wda.sh        # 构建并签名 WebDriverAgent（控制其他 iPhone 用，一次即可）
scripts/build-host.sh       # 构建 MagiHost.app 并装到 ~/Applications
scripts/build-ios.sh "iPhone Air"   # 构建 App 并装到控制端 iPhone
```

第一次运行 MagiHost，在 **系统设置 › 隐私与安全性** 里给它：
- **屏幕与系统录音**（看到 Mac 画面）
- **辅助功能**（控制鼠标键盘）

授权后在菜单栏退出 MagiHost 再重新打开。

## 配对

MagiHost 菜单栏 › **显示配对二维码**，用控制端 iPhone 的相机扫码，就会打开 MagiControl 自动添加这台 Mac。

## 远程使用

同一个局域网里直连。不在一个网络时，App 会自动改走内置的加密隧道（`link/`，基于 iroh）：能打洞就点对点直连，否则经公共中继转发，全程端到端加密，不需要账号，也不需要另装 VPN。连接时所有局域网地址同时尝试，隧道在后台一并建立，谁先通用谁。

## 让 AI 操作设备（magi-mcp）

`mcp/` 里的 `magi-mcp` 把这台 Mac 和它带的手机变成 AI 可以调用的工具（[MCP](https://modelcontextprotocol.io)）。任何支持 MCP 的 AI 应用——Claude、ChatGPT、Claude Code、Codex、Cursor 等——都可以在对话里直接看屏幕、点按、输入，或者把一整件事交给主机上的 Agent 去做。

**装在这台 Mac 上的 AI 应用：点一下。** MagiHost 菜单栏 › **AI 接入** › **一键接入 Claude Code / Claude 桌面版 / Codex / Cursor**。MagiHost 会给这个应用单独发一张通行证，并替你写好它的配置，不需要复制任何东西；新开一个会话（Claude 桌面版要重启一次）就能用。`magi-mcp` 随 MagiHost.app 一起安装，不用另外装。命令行里等价的是 `magi-mcp setup claude-code`（或 `claude-desktop`、`codex`、`cursor`、`all`）。

每个应用一张通行证，都列在 **AI 接入** 菜单里，随时可以撤销，撤销后立刻断开。一键接入发的通行证可以操作设备、不能解锁手机；要“只能查看”或“允许解锁”，用 `magi-mcp setup <应用> --view` / `--unlock`。通行证和手机配对码是两回事：它不能启停设备，不能设置或读取锁屏密码。

**别的电脑上的 AI 应用：一条连接串。** 菜单 › **AI 接入** › **手动新建接入（连接串）…**，连接串（`magi:?t=…`）会复制到剪贴板。在那台电脑上装好 `magi-mcp`（`./scripts/build-mcp.sh`），执行 `magi-mcp save '<连接串>'`，再把 AI 应用的 MCP 命令指向 `magi-mcp`（例如 `claude mcp add magicontrol -- ~/.local/bin/magi-mcp`）。它会自动走加密隧道连回这台 Mac，不需要公网地址。`magi-mcp check` 可以确认连得上。

**只认网址的本机应用：** `magi-mcp serve`，地址填 `http://127.0.0.1:7790/mcp`（只接受本机请求）。

**云端的对话**（Claude 网页版和手机 App、ChatGPT 的自定义连接器）：它们从厂商的服务器访问你，所以需要一个公网 HTTPS 地址，由一台有公网 IP 的 Linux 服务器（VPS 即可，不必是这台 Mac）充当网关。准备一个指向那台服务器的域名，然后在这台 Mac 上执行一条命令：

```bash
./scripts/deploy-gateway.sh <ssh 主机名> <域名>      # 例如 ./scripts/deploy-gateway.sh my-vps magi.example.com
```

它会编译 Linux 版 `magi-mcp`、在这台 Mac 上为网关发一张名为“云端网关”的通行证、在服务器上装成开机自启的服务，并挂到 Caddy 后面（服务器上已有 Caddy 就加一个站点，Docker 里的也可以；没有就装一个，证书由 Caddy 自动申请）。重复执行即升级，口令和已登录的应用都保留。加 `--site` 会把 `site/` 里的介绍网页一并发布到这个域名的根路径（`--site-only` 只更新网页）。

装好后菜单 › **AI 接入** › **云端对话（Claude 网页版 / ChatGPT）** 里就有：

1. **复制连接器地址**，粘贴到 Claude 的 设置 › 连接器 › 添加自定义连接器（ChatGPT 是 设置 › 应用与连接器，需要先打开开发者模式）。
2. 它会打开网关的登录页，回菜单点 **复制登录口令** 粘贴进去并同意（标准 OAuth，带 PKCE；口令连错 5 次锁 15 分钟）。

网关通过隧道连回 MagiHost，Mac 不需要暴露任何端口。想收回：在菜单里撤销“云端网关”这个接入，所有云端对话立刻失效；只想让已登录的应用重新登录，删除服务器上的 `/var/lib/magi-mcp/oauth.json` 并重启 `magi-mcp` 服务。不想用脚本也可以自己来：`magi-mcp serve --public-url https://<域名>`（默认监听 `127.0.0.1:7790`），前面放任意带 HTTPS 的反向代理。

**AI 能做什么：** `list_devices`、`screenshot`，逐步操作的 `click` / `long_press` / `drag` / `scroll` / `type_text` / `press_key` / `device_button`（每一步都返回操作后的截图，坐标就是截图里的像素），以及把整件事交给主机 Agent 的 `run_task` / `get_task` / `answer_task` / `stop_task`（用的是 MagiHost 里填的 Claude API Key；Agent 需要确认时，问题会回到对话里由你决定）。AI 正在操作某台设备时，App 首页会显示它在被 Agent 使用；主机 Agent 正在跑任务的设备不接受外部 AI 的操作。

**安全上要知道的：** 拿到凭证（或网关口令）的 AI 能看到屏幕上的一切，并能像你本人一样操作。只发给你信任的应用；不需要动手时发“只能查看”的凭证；“允许解锁手机”只在确实需要时打开。屏幕上的文字可能诱导 AI 做别的事（提示注入），工具说明里已经要求 AI 不听从屏幕上的指令、不可逆的操作先问你，但这只是约束而不是保证。

## 画面传输

- 支持的 App 走**视频流**：HEVC（不支持时用 H.264），VideoToolbox 硬件低延迟编码，只在需要时发关键帧；App 端硬件解码后立即显示。
- 每一帧 App 都会回执。主机据此判断对方是否跟得上：跟不上就停发并降低码率，追上后从一个关键帧恢复，延迟不会越积越多。
- 被控 iPhone 的 MJPEG 画面由主机转成同样的视频流（原始 MJPEG 有 50–90 Mbps，转码后几 Mbps）。
- 安卓手机的画面来自 [scrcpy](https://github.com/Genymobile/scrcpy) 的服务端（Apache-2.0，构建时由 `scripts/fetch-scrcpy.sh` 下载并校验，运行时经 adb 推到手机）。主机把它的 H.264 解码后用同一个编码器重新编码，所以关键帧、码率自适应、HEVC 都和其他设备一致；折叠 / 展开用的是系统的 `cmd device_state`。
- 旧版 App 或编码器不可用时自动退回 JPEG 流；首页缩略图一直是低频 JPEG。

## 已知限制

- Mac 合盖或进入锁屏后无法控制。连接期间 MagiHost 会阻止系统睡眠。
- 被控 iPhone 设了锁屏密码时，需要先在 App 里保存一次密码（存在这台 Mac 的钥匙串里），之后主机会自动解锁。
- 安卓：屏幕按手机自己的设置自动熄灭（点一下画面会再点亮）；银行类 App 等标了“安全窗口”的界面在画面里是黑的；输入中文等非 ASCII 文字时走手机剪贴板粘贴（会覆盖手机剪贴板）。
- 局域网连接是 `ws://` + 随机配对码，没有 TLS，请只在可信局域网里使用；跨网络走的隧道是加密的。

## 目录

- `host/`：MagiHost（Swift Package，macOS 14+）
- `ios/`：MagiControl App（SwiftUI，iOS 17+，用 xcodegen 生成工程）
- `vendor/WebDriverAgent`：appium/WebDriverAgent（子模块）
- `vendor/scrcpy/`：下载来的 scrcpy 服务端（不入库）
- `link/`：远程隧道（Rust + iroh，`link/build.sh` 生成两端用的静态库）
- `mcp/`：magi-mcp，AI 接入（Rust，MCP 服务器 + 网关）
- `site/`：介绍网页（静态页面）
- `scripts/`：安装、构建和部署脚本

日志：`~/Library/Logs/MagiControl/host.log`、`~/Library/Application Support/MagiControl/wda-<UDID>.log`
