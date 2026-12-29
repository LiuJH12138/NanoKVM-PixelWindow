<div align="center">

<img src="Assets/AppIcon.png" width="104" height="104" alt="NanoKVM PixelWindow App Icon" />

# NanoKVM PixelWindow

**Control a nearby Windows/Linux machine from your Mac inside a crisp, 60 Hz borderless native pixel window.**

[简体中文](README.md) · English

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
  <strong><a href="https://github.com/LiuJH12138/NanoKVM-PixelWindow/releases/download/v1.4.1/NanoKVM-PixelWindow-1.4.1-macOS-universal.dmg">Download v1.4.1 Universal DMG</a></strong>
  &nbsp;·&nbsp; <a href="#key-features">Features</a>
  &nbsp;·&nbsp; <a href="#quick-start">Quick Start</a>
  &nbsp;·&nbsp; <a href="#gestures--shortcuts">Shortcuts</a>
  &nbsp;·&nbsp; <a href="#offline-file-transfer">USB Transfer</a>
  &nbsp;·&nbsp; <a href="#build-from-source">Build from Source</a>
  &nbsp;·&nbsp; <a href="#troubleshooting--compatibility">FAQ</a>
</p>

</div>

> [!TIP]
> **v1.4.1 is now live** — adding a **zero-interrupt local CLI (`nanokvm-ctl`)** over an owner-only `0600` Unix socket (zero focus steal, zero modals, zero clipboard touch) and fixing background non-activating click Start-menu triggers, background typing self-cancellation, and back-to-back key-chord queue flushes. Grab the [v1.4.1 Universal DMG][dmg] directly.

<p align="center">
  <img src="Assets/Demo-v1.4.gif" width="100%" alt="NanoKVM PixelWindow v1.4.0 interactive showcase: borderless move and 1:1 snap, Option frosted HUD, offline Vision OCR marquee copy, and 2.0x local zoom" />
  <br />
  <sub><em>v1.4.0 showcase: borderless drag & 1:1 snap → hold <kbd>Option</kbd> for 60 Hz floating HUD → offline Vision OCR capture → <kbd>⌥</kbd> + scroll 2.0× zoom.</em></sub>
</p>

---

## Why a Native macOS Client?

**Sipeed NanoKVM-USB** captures HDMI video and forwards hardware HID keyboard/mouse input over USB — completely **agentless and offline**. **PixelWindow** is a third-party native Swift client built specifically for macOS that turns your target machine into a lightweight, distraction-free desktop window:

| Dimension | Browser Client | NanoKVM PixelWindow (Native macOS) |
| :--- | :--- | :--- |
| **Window & Sharpness** | Browser chrome eats screen space; scaling softens text | **100% borderless 1:1 pixel canvas** — sharp pixel-for-pixel 1080p on 4K Retina |
| **Capture & Latency** | Browser video pipeline overhead and tab throttling | **Native AVFoundation 60 Hz `YUVS`** + **IOKit ~6.5 ms HID serial** |
| **Mac Keyboard Ergonomics** | `⌘W` easily closes the tab; `⌘C/V` muscle memory breaks | Built-in **Mac-Friendly Keymap** (`⌘C/X/A/S/Z/W` → Windows `Ctrl`) |
| **Target → Mac Workflow** | Manual retyping or external screenshot tools | Native **macOS Vision Offline OCR**, 1:1 raw PNG snapshots & instant frame freeze |
| **Passwords & Long Text** | Relies on clipboard or fragile paste scripts | **Isolated masked password input** (zero clipboard read, never touches USB) |
| **Desktop Integration** | Trapped inside browser tabs | Always-on-top, All Spaces, window snapping, **View-Only mode**, Finder drag-and-drop |

---

## Key Features

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Assets/features-bento-en-dark.svg" />
    <source media="(prefers-color-scheme: light)" srcset="Assets/features-bento-en-light.svg" />
    <img src="Assets/features-bento-en-light.svg" width="100%" alt="NanoKVM PixelWindow Key Features" />
  </picture>
</p>

- **Zero-Chrome Borderless Workspace** — Pure video canvas during normal work; hold <kbd>Option</kbd> to summon a frosted-glass floating HUD displaying live resolution, refresh rate, `CAPS`/`NUM` LEDs, and quick actions (auto-collapses on narrow windows, or pin permanently). Includes size presets (`50%–150%` / Fit), one-click desktop snapping, immersive fullscreen, Always on Top, All Spaces, Size Lock, and a menu bar status item.
- **Low-Latency HID & Auto-Recovery** — Direct CH340/CH9329 serial I/O via IOKit with automatic video & serial reconnection after cable replug or Mac sleep/wake. Automatically releases all held keys and buttons before focus loss, menu open, port switch, or app quit. Includes **View-Only Mode** to prevent accidental clicks.
- **Offline Vision OCR, Raw Snapshots & Safe Text/Password Entry** — Extract text from the target screen locally using **macOS Vision OCR** (English & Chinese, zero cloud), copy/save **1:1 raw capture PNGs**, or **freeze the frame** while inspecting fast-scrolling logs. Send text back via an **isolated masked password dialog** (never reads clipboard, never writes to USB) or a full text panel supporting direct keystroke typing and UTF-8 / CRLF+BOM USB transfer.
- **Strict VID/PID-Locked HDMI Audio Monitor** — Independent CoreAudio session locked to NanoKVM's hardware ID so unplugging never hijacks your Mac's built-in microphone. Off by default, with optional auto-mute whenever the window loses focus.

---

## Hardware Topology

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Assets/topology-en-dark.svg" />
    <source media="(prefers-color-scheme: light)" srcset="Assets/topology-en-light.svg" />
    <img src="Assets/topology-en-light.svg" width="100%" alt="NanoKVM PixelWindow Local Hardware Topology" />
  </picture>
</p>

| Ideal Use Case | How PixelWindow Helps |
| :--- | :--- |
| **Dual-Machine Desk Setup** | Keep your monitor, keyboard, and mouse plugged into your Mac while placing Windows right next to Finder or your IDE. |
| **Air-Gapped / Firewall / BIOS Recovery** | Works as soon as the target outputs HDMI and accepts USB HID — no remote agent, no network, no firewall rules needed. |
| **Local-Only Privacy** | Video, HID input, audio, and USB drive files never leave your desk cables — zero cloud accounts or relay servers. |

---

## Quick Start

### 1. Connect Three Cables

| Computer Port | NanoKVM-USB Port | Purpose |
| :--- | :--- | :--- |
| Host Mac USB | **Host USB-C** | Receives 1080p 60 Hz video/audio and sends HID input |
| Target HDMI Out | **HDMI IN** | Captures target desktop video & HDMI audio |
| Target USB | **Target USB-C** | Injects hardware HID keyboard & mouse input |

> Keep your Mac display connected to your Mac. Connect **HDMI OUT** loop-through only if you want a second direct monitor. See the [Sipeed Quick Start Guide](https://wiki.sipeed.com/hardware/en/kvm/NanoKVM_USB/quick_start.html).

### 2. Install

- **Universal DMG (Recommended)**: [Download v1.4.1 Universal DMG][dmg] and drag **NanoKVM 原生窗口** into `/Applications` ([Release notes & SHA256](https://github.com/LiuJH12138/NanoKVM-PixelWindow/releases/tag/v1.4.1)).
- **Build from Source**: Run one command under [Build from Source](#build-from-source) to test and compile locally.

> [!TIP]
> The app is currently ad-hoc signed locally (not Apple notarized). If macOS blocks the first launch, verify the source and follow [Apple's guide to opening apps safely](https://support.apple.com/en-us/102445).

### 3. Grant Camera Permission & Pick Serial Port

1. Allow **Camera access** on first launch (macOS exposes USB capture cards as cameras).
2. Once video appears, choose NanoKVM's serial port from the **Control** menu (remembered automatically).
3. If the official browser client is holding the serial port, close that tab and click **Reconnect HID**.

---

## Gestures & Shortcuts

### Window, Scaling & Local Zoom

| Action | Gesture / Shortcut |
| :--- | :--- |
| **Control target machine** | Click, type, double-click, or scroll inside the focused window (first click when inactive only activates the window) |
| **Move borderless window** | Hold <kbd>Option</kbd> + left-drag anywhere on the canvas |
| **Proportional resize & 1:1 snap** | Drag any edge or corner (snaps magnetically to `100%` native pixels; hold <kbd>Shift</kbd> for free resize) |
| **Local zoom (`1×–4×`) & pan** | Hover target + <kbd>Option</kbd> + scroll to zoom; <kbd>Option</kbd> + right-drag to pan while zoomed |
| **Floating HUD / Context menu** | Hold <kbd>Option</kbd> to reveal top HUD; <kbd>Option</kbd> + right-click for the full control menu |
| **Restore 1:1 native pixel size** | Double-click any window edge or corner (fits screen automatically if space is limited) |
| **Close / Quit** | <kbd>⌘</kbd> + <kbd>W</kbd> (mapped to close remote tab in Mac-Friendly mode) / <kbd>⌘</kbd> + <kbd>Q</kbd> |

### Keymaps & Special Key Chords

| Feature | Behavior |
| :--- | :--- |
| **Standard (Default)** | <kbd>Command</kbd> → `Win`, <kbd>Control</kbd> → `Ctrl`, <kbd>Option</kbd> → `Alt` |
| **Mac-Friendly Office Mode** | Maps `⌘C / X / A / S / Z / W` to Windows `Ctrl` (prevents accidentally closing the KVM window) while keeping `⌘D / E` desktop shortcuts |
| **Swap Command & Control** | Matches physical Windows modifier layout; optionally lets `⌘V` send `Ctrl+V` directly |
| **Clipboard & Text Transfer** | <kbd>Control</kbd> + <kbd>V</kbd> pastes Windows clipboard; <kbd>⌘</kbd> + <kbd>V</kbd> opens smart Mac → Windows transfer (USB UTF-8 or direct typing) |
| **One-Click Special Chords** | Built-in `Ctrl+Alt+Del`, `Win+L`, `Alt+Tab`, `Print Screen`, `Ctrl+Shift+Esc`, `Win+Tab`, `Win+D`, `Win+E`, `Win+V`, `Win+Shift+S`, `Alt+F4`, `Ctrl+Alt+Tab` |

---

## Offline File Transfer

<p align="center">
  <img src="Assets/ModelSourcePreview.png" width="100%" alt="Mac Finder on the left dragging a source file into the target VS Code window inside NanoKVM PixelWindow on the right" />
  <br />
  <sub><em>Left: Host Mac Finder &nbsp;|&nbsp; Right: Target VS Code inside NanoKVM PixelWindow.</em></sub>
</p>

1. Plug an exFAT flash drive into NanoKVM's **USB-A** port, flip the physical switch to **H**, and wait for it to mount in Finder.
2. **Drag files or folders** from Finder straight onto the PixelWindow canvas. Each batch is copied into an isolated folder with live byte progress and cancel support.
3. Once **Safe Eject** completes, flip the switch to **T** to open the files on Windows. Before the next transfer, eject safely on Windows and flip back to **H**.

---

## Build from Source

Written in pure **Swift** using native Apple frameworks (`AppKit`, `AVFoundation`, `CoreAudio`, `Vision`, `IOKit`) with **zero third-party dependencies**. Targets **macOS 14+** (requires Xcode toolchain with **macOS 15+ SDK**).

```sh
# 1. Run full test suite (9 unit suites + 23 integration scenarios), build & launch
./test.sh && \
  ./build.sh "$PWD/.build/NanoKVM 原生窗口.app" && \
  open "$PWD/.build/NanoKVM 原生窗口.app"
```

```sh
# 2. Build a Universal binary (Apple Silicon + Intel); add --force to replace an existing app
./build.sh --universal "$PWD/.build/NanoKVM 通用版.app"

# 3. Run full tests plus a temporary end-to-end build and codesign check
./test.sh --with-build
```

<details>
<summary><strong>Zero-Interrupt Local Automation CLI (<code>nanokvm-ctl</code>)</strong></summary>

Bundled inside `NanoKVM 原生窗口.app/Contents/MacOS/nanokvm-ctl`, talking over a strictly owner-only (`0700` dir, `0600` socket, `getpeereid` UID check) local Unix domain socket — giving scripts and AI agents a complete keyboard + mouse + vision + USB transfer closed loop with zero foreground focus steal, zero modal alerts, and zero clipboard mutation:

```sh
CTL="/Applications/NanoKVM 原生窗口.app/Contents/MacOS/nanokvm-ctl"

# One-click PATH symlink install (defaults to ~/.local/bin/nanokvm-ctl)
"$CTL" install-cli

# Telemetry, visual waits & offline vision
"$CTL" status                                                   # Live JSON telemetry (macScreenLocked/measuredFPS/lastFrameAgeMs/human-agent/USB)
"$CTL" wait-ready --timeout-ms 5000                             # Wait until video & serial are ready
"$CTL" wait-change --region-px 0,0,960,540 --timeout-ms 5000 --after-screenshot /tmp/changed.jpg --max-dim 960 --format jpeg
"$CTL" wait-stable --stable-ms 450 --after-ocr --level fast --boxes
"$CTL" ocr --region 100,100,800,400 --boxes --level fast        # Accepts 0..1 normalized or >1 pixel regions, --level fast|accurate
"$CTL" screenshot -o /tmp/kvm.jpg --region-px 0,0,960,540 --max-dim 960 --format jpeg --quality 0.8

# Direct CH9329 HID mouse control (raw frame pixels 0..<W, 0..<H by default; --norm for 0..1 top-left)
"$CTL" move --x 960 --y 540 --quiet                             # --quiet/--compact prints minimal JSON on success
"$CTL" click --x 576 --y 567 --button left --count 1            # Left/right/middle click (--count 1|2|3; --modifiers allows ctrl,shift,alt only)
"$CTL" double-click --x 576 --y 567                             # Alias for click --count 2
"$CTL" right-click --x 576 --y 567                              # Alias for click --button right
"$CTL" drag --from-x 200 --from-y 300 --to-x 600 --to-y 300 --steps 12 --duration-ms 200
"$CTL" scroll --delta -3 --repeat 2                             # Positive=up, negative=down (omitting --x/--y scrolls at current pointer / center)

# Keyboard input, solo modifiers, hardware Alt+GBK Chinese typing & batching
printf '%s' 'C:\Temp\a=1+2' | "$CTL" type-text --wait --stdin   # Fast ASCII typing (supports --multiline)
printf '%s' '中文测试，Hello 123！' | "$CTL" type-text --unicode --wait --stdin  # Pure HID Alt+Numpad GBK/CP936 typing (zh-CN CP936 Windows locale; auto-toggles & restores NumLock)
printf '%s' '你好，世界！' | "$CTL" type-pinyin --wait --stdin   # Native macOS CFStringTransform Pinyin typing (works on en-US Windows with Microsoft Pinyin IME)
"$CTL" press-key shift                                          # Solo safe modifier taps (shift/lshift/rshift/ctrl/alt, e.g. Windows IME toggle)
"$CTL" press-key a --modifiers ctrl                             # Direct USB HID key chord (including equal)
"$CTL" send-combo win-space                                     # 12 built-in combos + win-space / ctrl-space / alt-shift / win-r
"$CTL" batch --json '[{"command":"click","x":500,"y":300},{"command":"wait-stable","stableMs":400},{"command":"screenshot","outputPath":"/tmp/res.jpg","maxDim":960,"imageFormat":"jpeg"}]'

# Transfer USB Drive CLI (lossless UTF-8 text & files without clipboard)
"$CTL" usb-status
printf '%s' 'Long Unicode text' | "$CTL" usb-send-text --stdin --filename note.txt
"$CTL" usb-send-files /path/to/file1 /path/to/folder
"$CTL" usb-eject

# Silent state & view toggles
"$CTL" set --freeze on --view-only off --zoom 1.0
```

> Safety & compatibility: Mouse commands strictly honor `viewOnly`, `frozen`, and serial pairing and forbid `Win`/`Command` click modifiers; blind HID actions are blocked by default when the host Mac screen is locked (`macScreenLocked: true`, override with `--allow-locked`); `type-text --unicode` (`--mode alt-gbk`) targets Simplified Chinese Windows CP936 standard inputs (non-GBK emoji are rejected; for non-CP936 environments or custom web inputs prefer `usb-send-text`).

</details>

<details>
<summary><strong>Project Architecture & Automated Verification</strong></summary>

- `Sources/Core/` — Pure, side-effect-free Swift state machines (`CapturePolicy`, `InputState`, `SerialCodec`, `SerialMachine`, `Geometry`, `ScreenSession`, `AudioPolicy`, `BatchPolicy`, `TextTyper`) verified offline without hardware.
- `Sources/Mac/` — Thin native macOS adapters (`Capture`, `PixelView`, `Controller`, `OverlayUI`, `ScreenTools`, `AudioMonitor`, `SerialPort`, `USBTransfer`).
- `Tests/` — **9 unit test suites** + **23 AppKit / virtual PTY / mock audio integration scenarios**, compiled with `-swift-version 5 -warnings-as-errors`.

</details>

---

## Troubleshooting & Compatibility

<details>
<summary><strong>Blurry text or sluggish mouse? Check these two settings first</strong></summary>

1. **Match Windows active signal to 1080p 60 Hz**: Open Windows *Settings → System → Display → Advanced display*, pick the NanoKVM display, and set both Desktop Mode and Active Signal Mode to **1920 × 1080 @ 60 Hz**. See [Sipeed FAQ](https://wiki.sipeed.com/hardware/en/kvm/NanoKVM_USB/faq.html).
2. **Keep "Background Forwarding" off for manual use**: In the **Control** menu, keep Background Forwarding disabled during normal interactive sessions so clicking activates the window and tracks cursor movement immediately.

</details>

<details>
<summary><strong>Verified Hardware & USB IDs</strong></summary>

Verified on Intel Mac + 4K display + Windows laptop + Sipeed NanoKVM-USB Standard (1080p 60 Hz `YUVS`, ~6.5 ms CH9329 HID RTT, HDMI audio monitoring, offline Vision OCR):

| Device | Reported Name | USB ID |
| :--- | :--- | :--- |
| Video Capture | `USB3 Video` | `345f:2131` |
| HDMI Audio | `USB3 Digital Audio` | `345F:2131` |
| HID Serial | `CH340` (`CH9329 HID`) | `1a86:7523` |

</details>

---

## Credits & Links

- **Author**: [LiuJH12138](https://github.com/LiuJH12138)
- **Hardware & Official Software**: Sipeed NanoKVM-USB — [Overview](https://wiki.sipeed.com/hardware/en/kvm/NanoKVM_USB/introduction.html) · [GitHub Repo](https://github.com/sipeed/NanoKVM-USB) · [Browser Deployment](https://wiki.sipeed.com/hardware/en/kvm/NanoKVM_USB/deployment.html)

<p align="center">
  <sub>If NanoKVM PixelWindow makes your dual-machine desk feel effortless, consider leaving a <strong>Star</strong>!</sub>
</p>

[dmg]: https://github.com/LiuJH12138/NanoKVM-PixelWindow/releases/download/v1.4.1/NanoKVM-PixelWindow-1.4.1-macOS-universal.dmg
