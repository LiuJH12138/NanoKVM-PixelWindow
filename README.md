<div align="center">

<img src="Assets/AppIcon.png" width="104" height="104" alt="NanoKVM PixelWindow App Icon" />

# NanoKVM PixelWindow

**用 Mac 的键鼠操作旁边的 Windows，把它的桌面放进一扇 60 Hz 无边框原生像素窗口。**

简体中文 · [English](README_EN.md)

<p>
  <a href="https://github.com/LiuJH12138/NanoKVM-PixelWindow/releases/latest">
    <img src="https://img.shields.io/github/v/release/LiuJH12138/NanoKVM-PixelWindow?style=flat-square&logo=github&color=2563EB&label=Release" alt="Latest Release" />
  </a>
  <img src="https://img.shields.io/badge/macOS-14.0%2B-111827?style=flat-square&logo=apple&logoColor=white" alt="macOS 14.0+" />
  <img src="https://img.shields.io/badge/Universal-Apple%20Silicon%20%26%20Intel-0891B2?style=flat-square" alt="Universal Binary" />
  <img src="https://img.shields.io/badge/Swift-Zero%20Dependencies-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift Zero Dependencies" />
  <a href="https://github.com/LiuJH12138/NanoKVM-PixelWindow/stargazers">
    <img src="https://img.shields.io/github/stars/LiuJH12138/NanoKVM-PixelWindow?style=flat-square&color=EAB308" alt="GitHub Stars" />
  </a>
</p>

<p>
  <strong><a href="https://github.com/LiuJH12138/NanoKVM-PixelWindow/releases/download/v1.4.1/NanoKVM-PixelWindow-1.4.1-macOS-universal.dmg">下载 v1.4.1 通用 DMG</a></strong>
  &nbsp;·&nbsp; <a href="#核心特性">核心特性</a>
  &nbsp;·&nbsp; <a href="#快速上手">硬件接线</a>
  &nbsp;·&nbsp; <a href="#操控与快捷键速查">操控速查</a>
  &nbsp;·&nbsp; <a href="#从-mac-传文件到被控端">U 盘传文件</a>
  &nbsp;·&nbsp; <a href="#在-mac-上构建与运行">源码构建</a>
  &nbsp;·&nbsp; <a href="#画质与兼容排查">常见问题</a>
</p>

</div>

> [!TIP]
> **v1.4.1 正式版已发布** — 在 v1.4.0（60 Hz `YUVS` 采集、Option 悬浮快捷条、离线 Vision OCR、安全密码直输、HDMI 音频监听）基础上，新增 **零打扰本地控制 CLI `nanokvm-ctl`**（零抢前台、零弹窗、零剪贴板触碰），并彻底修复后台点击误弹 Windows 开始菜单、后台长文本失焦自中断与紧接短键缺字问题。直接下载 [v1.4.1 通用 DMG][dmg] 即可使用。

<p align="center">
  <img src="Assets/Demo-v1.4.gif" width="100%" alt="NanoKVM PixelWindow v1.4.0 完整演示：无边框拖动与 1:1 磁吸缩放、Option 毛玻璃悬浮快捷条、离线 Vision OCR 框选识字复制，以及 2.0× 局部放大" />
  <br />
  <sub><em>v1.4.0 实景流程：无边框拖拽与 1:1 磁吸缩放 → 按住 <kbd>Option</kbd> 唤出 60 Hz 悬浮快捷条 → 离线 Vision OCR 框选复制 → <kbd>⌥</kbd> + 滚轮 2.0× 局部放大。</em></sub>
</p>

---

## 为什么做原生客户端？

**Sipeed NanoKVM-USB** 通过 HDMI 采集画面、经 USB 转发键鼠，让被控机**无需联网、无需安装任何远控软件**即可被操作。**PixelWindow** 是专为 macOS 打造的第三方原生 Swift 客户端，把被控桌面变成像普通 Mac 窗口一样轻盈的工作区：

| 对比维度 | 浏览器版 NanoKVM | NanoKVM PixelWindow (原生 macOS) |
| :--- | :--- | :--- |
| **窗口形态与清晰度** | 浏览器标签栏 + 工具栏占空间，缩放易发糊 | **100% 无边框逐像素窗口**，4K 2× 屏下 1080p 精准点对点渲染 |
| **采集帧率与延迟** | 受浏览器视频解码管线与后台降频影响 | **AVFoundation 原生 60 Hz `YUVS`** + **IOKit ~6.5 ms HID 串口** |
| **Mac 快捷键体验** | `⌘W` 易误关网页，`⌘C/V` 习惯割裂 | 内置 **Mac 办公顺手模式**（`⌘C/X/A/S/Z/W` 自动转 `Ctrl`，防误关窗口） |
| **反向取字与排障** | 需手工抄写报错或外部截图工具 | 原生 **macOS Vision 离线框选/整屏 OCR**、1:1 原始帧截图与画面冻结 |
| **密码与长文本输入** | 依赖剪贴板或逐字符粘贴 | **独立掩码密码框**（零剪贴板读取、禁写 U 盘）+ UTF-8 中转盘无损传文 |
| **桌面协作工作流** | 难以与 Finder 并排贴靠 | 置顶、全桌面、贴靠布局、**仅查看防误触**、Finder 拖放传文件 |

---

## 核心特性

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Assets/features-bento-dark.svg" />
    <source media="(prefers-color-scheme: light)" srcset="Assets/features-bento-light.svg" />
    <img src="Assets/features-bento-light.svg" width="100%" alt="NanoKVM PixelWindow 核心特性总览" />
  </picture>
</p>

- **纯净无边框桌面工作台** — 日常操控时界面零元素遮挡；按住 <kbd>Option</kbd> 唤出顶部毛玻璃快捷胶囊（实时分辨率、帧率、`CAPS`/`NUM` 硬件指示灯及高频动作，窄窗自动折叠，也可固定显示）；支持尺寸预设（`50%–150%` / 适配屏幕）、一键桌面贴靠（半屏/四角/居中）、沉浸全屏、窗口置顶、全桌面显示、锁定尺寸与菜单栏常驻图标。
- **低延迟键鼠直通与断线自愈** — 直接通过 IOKit 驱动 CH340/CH9329 串口，拔插线缆或 Mac 休眠唤醒后自动重连画面与键鼠；切走焦点、打开菜单、切换串口或退出应用前自动发送全按键释放，防止远端卡键；支持**仅查看模式**防误触。
- **双向信息流：离线 OCR、原始截图与安全文本/密码** — 从被控端取信息时，支持 **macOS Vision 本地离线识字**（中英混排，不联网）、1:1 原始采集帧 PNG 截图与**画面冻结**；向被控端发信息时，区分**普通文本面板**（支持预览编辑、显式确认多行逐字键入或一键 U 盘 UTF-8 / CRLF+BOM 传输）与**独立安全密码入口**（默认不读剪贴板、掩码输入、严格禁止落盘）。
- **严格绑定的 HDMI USB 音频监听** — 独立 CoreAudio 会话并严格校验 NanoKVM 硬件 VID/PID，拔出时等待重连而绝不误切 Mac 内置麦克风；默认关闭，开启后支持“仅窗口活跃时播放，切走自动静音”。

---

## 硬件拓扑与适用场景

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Assets/topology-dark.svg" />
    <source media="(prefers-color-scheme: light)" srcset="Assets/topology-light.svg" />
    <img src="Assets/topology-light.svg" width="100%" alt="NanoKVM PixelWindow 本地硬件连接与数据流拓扑" />
  </picture>
</p>

| 典型场景 | PixelWindow 带来的直接收益 |
| :--- | :--- |
| **双机共桌面办公 / 开发** | 显示器与键鼠继续接在 Mac 上，把 Windows 放在 Finder 或终端旁，切窗口即可无缝工作。 |
| **内网隔离 / BIOS / 无网排障** | 只要被控机还有 HDMI 输出与 USB 接口，无需系统联网或安装任何远控客户端，即可现场查 IP、改配置、进 BIOS。 |
| **数据留在本地桌面上** | 画面、键鼠、音频与中转 U 盘文件全部走物理线缆，零云账号、零中转服务器、无需开放网络共享端口。 |

---

## 快速上手

### 1. 接好三根物理线缆

| 电脑端接口 | NanoKVM-USB 端口 | 作用 |
| :--- | :--- | :--- |
| 主控 Mac 的 USB | **Host USB-C** | 接收 1080p 60 Hz 视频/音频并发送键鼠指令 |
| 被控电脑的 HDMI 输出 | **HDMI IN** | 采集被控电脑原生画面与 HDMI 音频 |
| 被控电脑的 USB | **Target USB-C** | 向被控电脑注入硬件 HID 键鼠输入 |

> Mac 原有显示器保持直连 Mac；如需在第二块屏幕实时观看同一路被控画面，可再接 NanoKVM 的 **HDMI OUT** 环出。参考 [Sipeed 官方接线教程](https://wiki.sipeed.com/hardware/zh/kvm/NanoKVM_USB/quick_start.html)。

### 2. 安装应用

- **直接安装（推荐）**：[下载 v1.4.1 通用 DMG][dmg]，将「NanoKVM 原生窗口」拖入「应用程序」目录（[版本说明与 SHA256](https://github.com/LiuJH12138/NanoKVM-PixelWindow/releases/tag/v1.4.1)）。
- **从源码构建**：按下方[在 Mac 上构建与运行](#在-mac-上构建与运行)一条命令即可完成测试与本地构建。

> [!TIP]
> 当前安装包采用本地临时签名（未经 Apple 公证）。首次打开如遇安全拦截，请确认来源后按 [Apple 首次打开说明](https://support.apple.com/zh-cn/102445) 放行。

### 3. 首次授权与接通键鼠

1. 首次启动时允许**摄像头权限**（macOS 将 USB 视频采集卡识别为摄像头）。
2. 画面出现后，在顶部菜单栏 **控制 → 键鼠串口** 中选择 NanoKVM 对应串口（后续自动记忆）。
3. 若串口被官方浏览器版占用，请先关闭对应浏览器标签页，再点击窗口内的「重连键鼠」。

---

## 操控与快捷键速查

### 窗口、缩放与局部放大

| 目标操作 | 手势 / 快捷键 |
| :--- | :--- |
| **操作被控电脑** | 激活窗口后直接点击、打字、双击或滚动（未激活时首次点击仅激活，防误触） |
| **移动无边框窗口** | 按住 <kbd>Option</kbd> + 鼠标左键拖动任意画面区域 |
| **等比缩放与 1:1 磁吸** | 拖动窗口任意边或角（接近 `100%` 自动磁吸至 1:1 原生像素；按住 <kbd>Shift</kbd> 自由微调） |
| **局部放大（1×–4×）** | 悬停目标位置，使用 <kbd>Option</kbd> + 滚轮缩放；放大时 <kbd>Option</kbd> + 右键拖动平移 |
| **唤出悬浮快捷条 / 控制菜单** | 按住 <kbd>Option</kbd> 显示顶部悬浮条；<kbd>Option</kbd> + 右键单击就近弹出完整菜单 |
| **恢复 1:1 原生像素大小** | 双击窗口边缘或四角（屏幕空间不足时自动等比适配） |
| **关闭窗口 / 退出应用** | <kbd>⌘</kbd> + <kbd>W</kbd>（Mac 顺手模式下转为关闭远端标签页） / <kbd>⌘</kbd> + <kbd>Q</kbd> |

### 键盘映射与常用快捷功能

| 模式 / 入口 | 说明 |
| :--- | :--- |
| **标准映射（默认）** | <kbd>Command</kbd> → `Win`，<kbd>Control</kbd> → `Ctrl`，<kbd>Option</kbd> → `Alt` |
| **Mac 办公顺手模式** | `⌘C / X / A / S / Z / W` 等高频编辑与关标签快捷键自动转为 Windows `Ctrl`，同时保留 `⌘D / E` 等桌面快捷键 |
| **交换 Command 与 Control** | 适合习惯 Windows 键盘物理位置的用户，亦支持按需让 `⌘V` 直接发送 `Ctrl+V` |
| **剪贴板与中转传文** | <kbd>Control</kbd> + <kbd>V</kbd> 使用 Windows 本机剪贴板；<kbd>⌘</kbd> + <kbd>V</kbd> 呼出智能传输面板（中转 U 盘或逐字键入） |
| **一键特殊组合键** | 菜单内置 `Ctrl+Alt+Del`、`Win+L`、`Alt+Tab`、`Print Screen`、`Ctrl+Shift+Esc`、`Win+Tab`、`Win+D`、`Win+E`、`Win+V`、`Win+Shift+S`、`Alt+F4`、`Ctrl+Alt+Tab` |

---

## 从 Mac 传文件到被控端

<p align="center">
  <img src="Assets/ModelSourcePreview.png" width="100%" alt="左侧是 Mac 的 Finder，右侧是被控端的 VS Code 窗口，拖动文件直接通过中转 U 盘传输" />
  <br />
  <sub><em>左：主控 Mac Finder &nbsp;|&nbsp; 右：NanoKVM PixelWindow 内的被控端 VS Code 窗口。</em></sub>
</p>

1. 将 exFAT 等双系统可读写的 U 盘插到 NanoKVM 的 **USB-A** 口，物理拨键切至 **H**，等待 U 盘出现在 Mac Finder。
2. 直接从 Finder 把文件或文件夹**拖入 PixelWindow 画面**（首次会按卷名绑定中转盘，之后可在「控制 → 选择中转 U 盘」更换）；每批文件会自动写入独立目录并按字节显示进度（途中随时可取消）。
3. 看到 **「U 盘已安全推出」** 提示后，把拨键切至 **T**，即可在 Windows 打开文件；下次传输前先在 Windows 安全弹出，再拨回 **H**。

> [!TIP]
> 传输多行文本到 Windows Excel 单个单元格时，可先在单元格内按 <kbd>F2</kbd> 进入编辑态，再按 <kbd>Control</kbd> + <kbd>V</kbd> 粘贴。如推出失败，请关闭占用该盘的程序并在 Finder 手动推出后再切换拨键。

<sub>演示图源码参考：<a href="https://github.com/pytorch/pytorch/blob/6c3ba919b09a804c59ea37bcc826150c054840e0/torch/nn/modules/transformer.py#L960-L977">PyTorch Transformer</a> · <a href="https://github.com/huggingface/transformers/blob/3d2d3b3f7bed13f858da128cd932a2f8d36e1490/src/transformers/models/deepseek_v3/modeling_deepseek_v3.py">DeepSeek-V3</a> · <a href="https://github.com/huggingface/transformers/blob/3d2d3b3f7bed13f858da128cd932a2f8d36e1490/src/transformers/models/qwen3/modeling_qwen3.py">Qwen3</a></sub>

---

## 在 Mac 上构建与运行

全项目使用纯 **Swift** 与苹果系统原生框架（`AppKit` / `AVFoundation` / `CoreAudio` / `Vision` / `IOKit`），**零第三方依赖**。部署目标为 **macOS 14+**，编译需要带 **macOS 15+ SDK** 的 Xcode 工具链。

```sh
# 1. 运行全量检查（9 组单元测试 + 23 项集成场景），构建当前架构应用并启动
./test.sh && \
  ./build.sh "$PWD/.build/NanoKVM 原生窗口.app" && \
  open "$PWD/.build/NanoKVM 原生窗口.app"
```

```sh
# 2. 构建 Intel + Apple Silicon 通用版（若需覆盖已有同名应用可追加 --force）
./build.sh --universal "$PWD/.build/NanoKVM 通用版.app"

# 3. 附带临时目录端到端构建与签名验证
./test.sh --with-build
```

<details>
<summary><strong>零打扰本地自动化 CLI（<code>nanokvm-ctl</code>）</strong></summary>

应用内置了仅当前用户可访问（目录 `0700`、Unix Socket `0600`、`getpeereid` 同 UID 校验）的本地控制工具 `NanoKVM 原生窗口.app/Contents/MacOS/nanokvm-ctl`，适合脚本或 AI Agent 在**不抢占 Mac 前台焦点、不弹出模态框、不触碰用户剪贴板**的前提下完成完整的键鼠 + 视觉 + 中转 U 盘闭环操控：

```sh
CTL="/Applications/NanoKVM 原生窗口.app/Contents/MacOS/nanokvm-ctl"

# 一键安装到 PATH（默认 ~/.local/bin/nanokvm-ctl，安装后可直接用 nanokvm-ctl）
"$CTL" install-cli

# 状态观测、就绪等待与离线视觉读取
"$CTL" status                                                   # 实时 JSON 状态（含 macScreenLocked/measuredFPS/lastFrameAgeMs/人机协同/U盘状态）
"$CTL" wait-ready --timeout-ms 5000                             # 等待视频与串口均就绪
"$CTL" wait-change --region-px 0,0,960,540 --timeout-ms 5000 --after-screenshot /tmp/changed.jpg --max-dim 960 --format jpeg
"$CTL" wait-stable --stable-ms 450 --after-ocr --level fast --boxes
"$CTL" ocr --region 100,100,800,400 --boxes --level fast        # 支持 0..1 归一化或 >1 像素区域，--level fast|accurate
"$CTL" screenshot -o /tmp/kvm.jpg --region-px 0,0,960,540 --max-dim 960 --format jpeg --quality 0.8

# 原生 CH9329 HID 鼠标控制（默认原始视频帧像素坐标 0..<W, 0..<H；加 --norm 用 0..1 归一化坐标）
"$CTL" move --x 960 --y 540 --quiet                             # --quiet/--compact 成功时仅输出精简结果 JSON
"$CTL" click --x 576 --y 567 --button left --count 1            # 左/右/中键单击、多击（--count 1|2|3，--modifiers 仅允许 ctrl,shift,alt）
"$CTL" double-click --x 576 --y 567                             # 双击快捷别名（等价 click --count 2）
"$CTL" right-click --x 576 --y 567                              # 右键快捷别名（等价 click --button right）
"$CTL" drag --from-x 200 --from-y 300 --to-x 600 --to-y 300 --steps 12 --duration-ms 200
"$CTL" scroll --delta -3 --repeat 2                             # 滚轮（正数向上、负数向下；省略 --x/--y 时在当前指针位置/默认画面中心滚动）

# 键盘输入、独立修饰键、纯硬件中文直输与多步批处理
printf '%s' 'C:\Temp\a=1+2' | "$CTL" type-text --wait --stdin   # 高速 ASCII 逐字键入（支持 --multiline）
printf '%s' '中文测试，Hello 123！' | "$CTL" type-text --unicode --wait --stdin  # 无 U 盘纯硬件 Alt+小键盘 GBK/CP936 中文直输（仅限简体中文 CP936 系统区域 Windows，自动切 NumLock 并复原）
printf '%s' '你好，世界！' | "$CTL" type-pinyin --wait --stdin   # macOS 原生 CFStringTransform 拼音直输（英文系统区域 Windows + 微软拼音输入法可用）
"$CTL" press-key shift                                          # 支持独立敲击安全修饰键（shift/lshift/rshift/ctrl/alt，如 Windows IME 切换）
"$CTL" press-key a --modifiers ctrl                             # 精确 USB HID 快捷键（含 equal 等）
"$CTL" send-combo win-space                                     # 12 项系统组合键 + win-space / ctrl-space / alt-shift / win-r
"$CTL" batch --json '[{"command":"click","x":500,"y":300},{"command":"wait-stable","stableMs":400},{"command":"screenshot","outputPath":"/tmp/res.jpg","maxDim":960,"imageFormat":"jpeg"}]'

# 中转 U 盘 CLI（长中文 / 大文件无损跨端传输）
"$CTL" usb-status
printf '%s' '长段中文内容' | "$CTL" usb-send-text --stdin --filename note.txt
"$CTL" usb-send-files /path/to/file1 /path/to/folder
"$CTL" usb-eject

# 静默视图与防护状态切换
"$CTL" set --freeze on --view-only off --zoom 1.0
```

> 安全防护：鼠标命令严格遵守 `viewOnly`、`frozen` 与串口配对状态并禁止 `Win`/`Command` 点击修饰键；Mac 处于锁屏态时默认阻止盲操作（可查 `macScreenLocked` 或显式传 `--allow-locked`）；`type-text --unicode`（`--mode alt-gbk`）适用于简体中文 Windows CP936 原生/标准输入框（不支持超出 GBK 范围的 Emoji，个别非标准 Web/Electron 控件或非 CP936 环境建议改用 `usb-send-text`）。

</details>

<details>
<summary><strong>查看工程架构与自动化测试覆盖</strong></summary>

```text
NanoKVM-PixelWindow/
├── Sources/
│   ├── Core/               # 纯 Swift 无副作用核心状态机（可完全离线单测）
│   │   ├── AudioPolicy.swift       # 严格 VID/PID 设备匹配与静音策略
│   │   ├── BatchPolicy.swift       # U 盘批次传输与安全替换裁决
│   │   ├── CapturePolicy.swift     # 60 Hz YUVS 格式评分与设备绑定
│   │   ├── Geometry.swift          # 1:1 原生像素、磁吸缩放、贴靠与坐标映射
│   │   ├── InputState.swift        # CH9329 按键状态机、顺手映射与断线释键
│   │   ├── ScreenSession.swift     # 冻结/框选/OCR 会话代次与失效管理
│   │   ├── SerialCodec.swift       # CH9329 HID 协议帧编解码
│   │   ├── SerialMachine.swift     # 串口重连与退避状态机
│   │   └── TextTyper.swift         # 文本键入过滤、密码掩码隔离与 UTF-8 规则
│   ├── Mac/                # macOS 原生系统桥接与无边框界面
│   │   ├── AudioMonitor.swift      # CoreAudio 独立监听会话
│   │   ├── Capture.swift           # AVFoundation 60 Hz 采集与原始帧解码
│   │   ├── Controller.swift        # 窗口/菜单/状态协调与生命周期管理
│   │   ├── OverlayUI.swift         # Option 毛玻璃悬浮快捷条、HUD 与输入面板
│   │   ├── PixelView.swift         # 零边框画布、局部缩放平移与指针路由
│   │   ├── ScreenTools.swift       # Vision 本地离线 OCR 与 PNG 原始截图
│   │   ├── SerialPort.swift        # IOKit 串口枚举与非阻塞读写
│   │   └── USBTransfer.swift       # 中转盘写入、字节进度与安全推出
│   └── App/main.swift
└── Tests/
    ├── Unit/               # 9 组单元测试（输入、几何、传输、帧校验、面板、音频等）
    └── Integration/        # 23 项 AppKit + 虚拟 PTY + 模拟音频生命周期集成测试
```

所有检查均在 `-swift-version 5 -warnings-as-errors` 下运行，构建脚本会先在临时暂存目录组装并完成签名校验，再原子替换到目标路径。

</details>

---

## 画质与兼容排查

<details>
<summary><strong>为什么做 1:1 原生像素窗口？</strong></summary>

当被控机输出 `1920 × 1080`、主控 Mac 连接 4K 显示器（2× Retina 缩放）时，强行铺满屏幕会让小字发虚。PixelWindow 在 2× 缩放下以 `960 × 540` macOS 坐标点精准承载 `1920 × 1080` 物理采集像素，画面锐利度与原生窗口一致，旁边还能从容摆放 Finder、浏览器和终端。

</details>

<details>
<summary><strong>画面小字发糊，或感觉鼠标不跟手怎么办？</strong></summary>

1. **核对 Windows 活动信号分辨率与刷新率**：在 Windows「设置 → 系统 → 屏幕 → 高级显示」选中 NanoKVM 外接显示器，将桌面模式与活动信号模式都设为 **1920 × 1080 @ 60 Hz**（避免 1920×1200 缩放到 1080p）。另见 [Sipeed 画质排查说明](https://wiki.sipeed.com/hardware/zh/kvm/NanoKVM_USB/faq.html)。
2. **确认已关闭「允许后台转发」**：在顶部「控制」菜单中，日常手动操作请保持**关闭「允许后台转发」**（该项仅用于不抢占前台焦点的自动化后台投递场景），以便点击即聚焦并实时跟手。
3. **升级至 v1.4.0**：v1.4.0 已移除采集连接帧率节流，实测维持原生 `1920×1080 · 60 Hz · YUVS` 输出与 `~6.5 ms` CH9329 串口往返延迟。

</details>

<details>
<summary><strong>实测硬件环境与 USB 设备标识</strong></summary>

已在 Intel Mac + 4K 显示器 + Windows 笔记本 + Sipeed NanoKVM-USB 标准版上完成全链路真机实测（1080p 60 Hz `YUVS` 采集、CH340 低延迟键鼠、HDMI USB 音频监听、离线 Vision OCR、边角缩放与 1:1 复原）：

| 子设备 | 实测名称 | USB ID |
| :--- | :--- | :--- |
| 视频采集 | `USB3 Video` | `345f:2131` |
| HDMI 音频 | `USB3 Digital Audio` | `345F:2131` |
| 键鼠串口 | `CH340` (`CH9329 HID`) | `1a86:7523` |

> 其他硬件批次或固件版本的设备标识可能略有差异，应用支持在「控制」菜单中手动指定视频、音频与串口设备。

</details>

---

## 致谢与相关链接

- **作者**：[LiuJH12138](https://github.com/LiuJH12138)
- **硬件与官方生态**：NanoKVM-USB 硬件及官方浏览器版软件由 **Sipeed** 提供 — [产品介绍](https://wiki.sipeed.com/hardware/zh/kvm/NanoKVM_USB/introduction.html) · [NanoKVM-USB 仓库](https://github.com/sipeed/NanoKVM-USB) · [官方浏览器版部署教程](https://wiki.sipeed.com/hardware/zh/kvm/NanoKVM_USB/deployment.html)

<p align="center">
  <sub>如果 NanoKVM PixelWindow 让你的双机桌面更顺手，欢迎点一颗 <strong>Star</strong> 支持！</sub>
</p>

[dmg]: https://github.com/LiuJH12138/NanoKVM-PixelWindow/releases/download/v1.4.1/NanoKVM-PixelWindow-1.4.1-macOS-universal.dmg
