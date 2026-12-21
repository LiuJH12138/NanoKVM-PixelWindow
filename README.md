<h1 align="center"><img src="Assets/AppIcon.png" width="48" height="48" align="middle" alt=""> NanoKVM PixelWindow</h1>

<p align="center"><strong>用 Mac 的键鼠操作旁边的 Windows，把它的桌面放进一扇无边框窗口。</strong></p>

<p align="center"><a href="https://github.com/LiuJH12138/NanoKVM-PixelWindow/releases/tag/v1.3.0">已发布 v1.3.0</a> &nbsp;·&nbsp; macOS 14+ &nbsp;·&nbsp; Intel 和 Apple 芯片</p>

<p align="center"><strong><a href="https://github.com/LiuJH12138/NanoKVM-PixelWindow/releases/download/v1.3.0/NanoKVM-PixelWindow-1.3.0-macOS-universal.dmg">下载 v1.3.0 安装包</a></strong> · <a href="#快速上手">快速上手</a> · <a href="#从-mac-传文件到被控端">U 盘传文件</a> · <a href="#兼容范围与画质">画质排查</a></p>

当前源码分支是 **v1.4.0 预览版**。想试试[新功能](#源码预览版的新功能)，可以按下方步骤[从源码构建](#在-mac-上构建和运行)。

![Mac 桌面上的被控端窗口从左下移到右上，随后等比放大，最后恢复原生大小。](Assets/WindowGestures.webp)

**Sipeed NanoKVM-USB** 负责采集被控机的 HDMI 画面，并通过 USB 把键鼠输入送回去。**PixelWindow** 是运行在 Mac 本地的第三方客户端。按住 **Option** 拖动画面，就能把 Windows 挪到 Finder 旁边。拖动边角可以等比缩放。

## 本地控制与现场运维

| 什么时候用 | 这套连接能做什么 |
| --- | --- |
| 两台电脑共用一套桌面设备 | 显示器、键盘和鼠标继续接在 Mac 上。在采集窗口里操作 Windows，切回 Mac 应用就能继续手头的工作。 |
| 被控机离线，或防火墙限制远程桌面 | 只要被控机仍有 HDMI 输出并接受 USB 键鼠，就能在现场查看画面、检查 IP 地址或恢复网络配置。被控机无需安装远控客户端。 |
| 屏幕内容和文件需要留在本地 | 画面与键鼠输入通过线缆传递，无需云账号或中转服务器。传文件走自己选定的 U 盘，无需开放网络共享端口。 |

## 快速上手

**1. 接好三根线。** 以下是我使用 Sipeed NanoKVM-USB 标准版连接 Windows 笔记本的方式。

| 电脑端 | NanoKVM 端口 | 用途 |
| --- | --- | --- |
| 主控 Mac 的 USB | Host USB-C | 接收视频并发送键鼠操作 |
| 被控电脑的 HDMI 输出 | HDMI IN | 采集被控电脑画面 |
| 被控电脑的 USB | Target USB-C | 让被控电脑接收键鼠输入 |

Mac 的显示器继续接在 Mac 上。需要在另一块显示器直接看同一路被控画面时，再连接 NanoKVM 的 HDMI 环出。[Sipeed 官方接线教程](https://wiki.sipeed.com/hardware/zh/kvm/NanoKVM_USB/quick_start.html)

**2. 在 Mac 上安装。** [下载 v1.3.0 通用 DMG][dmg]，打开后将「NanoKVM 原生窗口」拖入「应用程序」。当前安装包采用本地临时签名，尚未经过 Apple 公证。如果 macOS 提示无法验证开发者，请先确认下载来源。[版本说明与校验值](https://github.com/LiuJH12138/NanoKVM-PixelWindow/releases/tag/v1.3.0) · [Apple 首次打开说明](https://support.apple.com/zh-cn/102445)

**3. 打开画面并接通键鼠。** 首次启动时允许摄像头权限，macOS 会把 USB 采集卡识别为摄像头。看到被控桌面后，从 Mac 菜单栏的「控制」选中 NanoKVM 对应的串口，再在窗口内点击或打字。应用会记住这个选择。如果串口被官方浏览器版占用，先关闭对应的控制页。

## 在 Mac 显示器上移动和缩放窗口

| 想做什么 | 怎么操作 |
| --- | --- |
| 操作被控电脑 | 窗口激活后，在画面内点击、打字或滚动，画面内的双击也会传给被控端 |
| 移动整个窗口 | 按住 **Option** 拖动画面 |
| 等比放大或缩小 | 拖动任意边缘或角（接近 100% 时自动磁吸到 1:1 原生像素，按住 Shift 可自由微调） |
| 局部放大与平移 | 鼠标悬停目标处，用 **Option + 滚轮** 调节 **1×–4×** 放大倍率；放大时 **Option + 右键拖动** 平移画面 |
| 就近呼出快捷操控 | 按住 **Option** 显现顶部悬浮快捷条，或 **Option + 右键单击** 弹出完整控制菜单 |
| 恢复原生像素大小 | 双击窗口边缘或角。桌面空间不足时会等比缩小 |
| 关闭窗口或退出应用 | **Command + W**（Mac 顺手键位下改为关闭远端标签页）或 **Command + Q** |

「控制」菜单分别显示画面与键鼠的状态。画面在线但键鼠离线时，窗口也会提示，可直接点「重连键鼠」。如果断线时正在输入，请先核对被控端已收到的内容，再从缺失处继续。

窗口有焦点时，**Command** 对应 Windows 键，**Option** 对应 Alt。打开 Mac 上的菜单、弹窗或切走窗口会释放按键并暂停转发。Windows 中按键的字符由被控机当前的键盘布局和输入法决定，输入英文公式时可先切到 Windows 的英文布局。

按 **Control + V** 使用 Windows 自己的剪贴板。按 **Command + V** 可将 Mac 剪贴板文字通过中转 U 盘传送。确认后，应用把中文、全角标点、换行及空格原样写入 UTF-8 文本。等 U 盘安全推出，把拨键切到 **T**，在 Windows 打开文本并复制到目标软件。要把多行文字放在 Excel 的同一个单元格里，先按 **F2** 进入编辑，再按 **Control + V**。

## 源码预览版的新功能

**断线重连。** 拔插设备或将 Mac 从睡眠中唤醒后，v1.4.0 会尝试自动恢复画面和键鼠。也可以在「控制」菜单里分别选择视频设备和键鼠串口，单独点「重连画面」或「重连键鼠」。切换串口或退出应用前，PixelWindow 会先尝试通知被控机松开所有按键和鼠标按钮。

**从 Finder 切回窗口。** 窗口未激活时，第一次点击只激活窗口，避免误点 Windows 里的按钮。左上角的小提示会显示转发状态，暂停时会说明原因，给底部的任务栏留出空间。

**把窗口放在顺手的位置。** 我把 Windows 放在 Finder 旁边时，可以选「锁定窗口尺寸」，把边缘和四角也留给被控机。应用会记住缩放比例，想按原生像素显示时，选「恢复原生大小 (1:1)」。还可以按需打开「窗口置顶」、「在所有桌面显示」和「允许后台转发」（供不抢占前台焦点的后台投递场景使用；日常手动操作建议保持关闭，以便点击即激活窗口并实时跟随鼠标移动）。

**发送特殊组合键。** 在「控制 → 发送特殊组合键」里可以直接选 `Ctrl+Alt+Del`、`Win+L`、`Alt+Tab`、`Print Screen`、`Ctrl+Shift+Esc`、`Win+Tab`，以及 `Win+D`、`Win+E`、`Win+V`、`Win+Shift+S`、`Alt+F4`、`Ctrl+Alt+Tab`。

**更顺手的 Mac 键位映射。** 除默认标准映射（Command → Win，Control → Ctrl）外，还可在「控制 → 键盘映射」切换 **Mac 办公顺手模式**（`⌘C/X/A/S/Z/W` 等常用编辑和标签页快捷键自动映射为 Windows `Ctrl`，避免误按 `⌘W` 关闭 KVM 窗口，同时保留 `⌘D/E` 等 Windows 桌面快捷键）或 **交换 Command 与 Control**，也支持按需让 `⌘V` 直接发送 Windows `Ctrl+V`。

**双向截图、离线 OCR 与画面冻结（Windows → Mac）。** 基于 macOS 原生 Vision 离线识字与原始采集帧：可直接框选或整屏 **OCR 识字并复制到 Mac 剪贴板**（支持中英文，全程本地不联网），也可一键复制或保存 **1:1 原始分辨率 PNG 截图**，或一键 **冻结当前画面** 方便核对滚动日志与报错。

**从 Mac 传文字与密码。** 提供独立的「发送普通文本到 Windows…」与「发送密码（掩码直输）…」入口：密码入口默认不读剪贴板、使用掩码框且禁止导出到 U 盘；普通文本支持预览编辑、显式确认多行 Enter/Tab 逐字键入，也可一键走中转 U 盘 UTF-8 传输（可选旧版 Windows CRLF + UTF-8 BOM 兼容）。向 U 盘复制时会按字节显示进度，途中可以取消。

**零打扰悬浮快捷条、菜单栏图标与桌面工作台。** 正常操作时保持 100% 无边框纯净画面；按住 **Option** 立即显现顶部毛玻璃快捷胶囊（实时显示分辨率、刷新率、`CAPS`/`NUM` 硬件指示灯及高频操作按钮，窄窗自动折叠，也可选择固定显示），支持 **Option + 右键** 就近弹出控制菜单，并提供 macOS 顶部菜单栏常驻图标、**仅查看模式（防误触）**、**沉浸全屏**、尺寸预设（50%–150%/适配屏幕）、一键桌面贴靠（半屏/四角/居中）、焦点状态细边框和可选 **HDMI USB 音频监听**（独立音频会话、严格设备绑定防误切其他麦克风，默认关闭，支持仅在窗口活跃时播放/切走静音）。

## 从 Mac 传文件到被控端

![左侧是 Mac 的 Finder，右侧是被控端的 VS Code 窗口，编辑器中可见 Transformer 的自注意力代码。](Assets/ModelSourcePreview.png)

1. 将两台电脑都能读写的 U 盘（例如 exFAT）接到 NanoKVM 的 USB-A 口，把拨键切到 **H**，等 U 盘出现在 Finder。
2. 从 Finder 把文件或文件夹拖入采集窗口。首次传输时按卷名选定中转盘，以后可通过「控制 → 选择中转 U 盘」更换。每一批文件都会放入 U 盘根目录下的独立文件夹。
3. 看到 **「U 盘已安全推出」** 后，把拨键切到 **T**，在 Windows 打开这批文件。下一批传输前，先在 Windows 安全弹出 U 盘，再拨回 **H**。

如果复制完成但推出失败，关闭占用 U 盘的程序，在 Finder 中手动推出后再切换。

图中展示的模型源码来自 [PyTorch Transformer 的自注意力实现](https://github.com/pytorch/pytorch/blob/6c3ba919b09a804c59ea37bcc826150c054840e0/torch/nn/modules/transformer.py#L960-L977)、[DeepSeek-V3](https://github.com/huggingface/transformers/blob/3d2d3b3f7bed13f858da128cd932a2f8d36e1490/src/transformers/models/deepseek_v3/modeling_deepseek_v3.py) 和 [Qwen3](https://github.com/huggingface/transformers/blob/3d2d3b3f7bed13f858da128cd932a2f8d36e1490/src/transformers/models/qwen3/modeling_qwen3.py)。

## 兼容范围与画质

**为什么做原生像素窗口？** 我的 Windows 笔记本输出 1080p，Mac 接的是 4K 显示器。把画面铺满屏幕，小字也跟着放大。我想在 Mac 桌面上留一块区域给 Windows，既能读代码，旁边也能放自己的应用。在我的 2× 显示缩放设置下，窗口占 **960 × 540 个 macOS 坐标点**，正好显示 **1920 × 1080 个采集像素**。

**文字发糊时先看哪里？** 在 Windows 的「设置 → 系统 → 屏幕 → 高级显示」中选中 NanoKVM 对应的外接屏。我这台电脑原先把 1920 × 1200 的桌面输出为 1920 × 1080 的 HDMI 信号。把桌面和活动信号都调到 **1920 × 1080**，并选择 **60 Hz** 输出后，小字清楚了。实际采集帧率还取决于 USB 连接和主控设备。[Sipeed 画质排查说明](https://wiki.sipeed.com/hardware/zh/kvm/NanoKVM_USB/faq.html)

**实测硬件。** 我用 Intel Mac、4K 显示器、Windows 笔记本和 NanoKVM-USB 标准版验证了 1080p 60 Hz（`YUVS`）无损采集、CH340 串口低延迟键鼠转发、HDMI 音频监听、离线 Vision OCR、边角缩放和双击复原。当前识别的视频设备是 `USB3 Video`（USB ID `345f:2131`），音频设备为 `USB3 Digital Audio`（`345F:2131`），串口为 CH340（`1a86:7523`）。其他硬件版本的标识可能不同。

## 在 Mac 上构建和运行

工程使用 Swift、AppKit、AVFoundation、CoreAudio、Vision 和 IOKit（零第三方依赖）。部署目标为 macOS 14 或更新版本，编译需要包含 macOS 15 或更新 SDK 的 Xcode 工具链。在这份预览版源码的根目录打开终端，先跑测试，再为当前 Mac 构建并打开应用。

```sh
./test.sh &&
  ./build.sh "$PWD/.build/NanoKVM 原生窗口.app" &&
  open "$PWD/.build/NanoKVM 原生窗口.app"
```

`./test.sh` 会检查脚本和应用源码，运行单元测试和集成测试。用 `./test.sh --with-build` 还会在临时目录里构建一次并验证签名，结束后自动清理。

要让同一个应用能在 Intel 和 Apple 芯片的 Mac 上运行，可以构建通用版。

```sh
./build.sh --universal "$PWD/.build/NanoKVM 通用版.app"
```

脚本会先在输出目录里组装新应用，完成本地签名并验证通过后再移到指定路径。已有同名应用时会停止。确认要替换时，加上 `--force`，例如 `./build.sh --force "$PWD/.build/NanoKVM 原生窗口.app"`。

## 项目与硬件

PixelWindow 作者为 [LiuJH12138](https://github.com/LiuJH12138)。NanoKVM-USB 硬件及官方软件由 Sipeed 提供，也可以按官方教程在本机运行浏览器版。[产品介绍](https://wiki.sipeed.com/hardware/zh/kvm/NanoKVM_USB/introduction.html) · [NanoKVM-USB 仓库](https://github.com/sipeed/NanoKVM-USB) · [浏览器版部署教程](https://wiki.sipeed.com/hardware/zh/kvm/NanoKVM_USB/deployment.html)

[dmg]: https://github.com/LiuJH12138/NanoKVM-PixelWindow/releases/download/v1.3.0/NanoKVM-PixelWindow-1.3.0-macOS-universal.dmg
