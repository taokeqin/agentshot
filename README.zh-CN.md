# agentshot

[English](README.md) | 简体中文

一个 **agent-first 的 macOS 截图 CLI**，用 [Blood](https://github.com/anomalyco/blood) 编写，系统能力通过一个很薄的 Objective-C / ScreenCaptureKit 桥接层调用。

设计目标：默认不需要人交互，每条命令输出一个 JSON 对象，返回稳定的退出码、绝对路径、像素尺寸、缩放比例和 SHA-256，agent 可以「枚举 → 精确选择 → 捕获 → 标注/遮挡 → 校验」一气呵成。

## Samples

交互式标注编辑器（`agentshot pick`，示例页面为 [anomalyco/blood](https://github.com/anomalyco/blood)）：

![agentshot annotation editor](assets/sample-editor.png)

导出结果：彩色 Box / Arrow / Text，以及 Solid / Stripes / Dots 三种不透明 Redact 样式：

![agentshot annotated output](assets/sample-output.png)

## 安装

目前仅支持 **macOS 15.2+ Apple Silicon (arm64)** —— AppKit / ScreenCaptureKit / Carbon 桥和 Blood 的 macOS 预编译工具链都只提供 arm64；暂不支持 Linux / Windows。

用 curl 安装最新预编译二进制：

```sh
curl -fsSL https://raw.githubusercontent.com/taokeqin/agentshot/main/install.sh | sh
```

指定版本或自定义安装目录：

```sh
curl -fsSL https://raw.githubusercontent.com/taokeqin/agentshot/main/install.sh | sh -s -- --version 0.4.0
curl -fsSL https://raw.githubusercontent.com/taokeqin/agentshot/main/install.sh | sh -s -- --dir "$HOME/.local/bin"
```

`install.sh` 会从 GitHub Releases 下载 `agentshot-macos-arm64.tar.gz` 和 `SHA256SUMS.txt`，校验 SHA-256，默认安装到 `~/.local/bin/agentshot`，并验证二进制可运行。必要时把 `~/.local/bin` 加入 `PATH`，然后运行 `agentshot doctor --json`，把屏幕录制权限授予运行 agent 的终端/宿主应用。

预编译包、校验文件和发布说明见 [Releases](https://github.com/taokeqin/agentshot/releases)。每个 `v*` tag 会触发 `.github/workflows/release.yml` 在 `macos-15`（arm64）上执行 check / test / lint / build / 打包 / 发布；`.github/workflows/ci.yml` 在 `main` 和 PR 上执行同样的检查。

## Agent 发现（Skill）

`agentshot` 内置了一份 agent `SKILL.md`。coding agent 会从 skills 目录发现已安装的技能；用下面的命令安装到标准位置：

```sh
agentshot install-skill --target all --json
```

默认 `--target auto` 会安装到所有已存在的标准 skill 根目录（`~/.agents/skills`、`~/.claude/skills`、`~/.codex/skills`、`~/.config/opencode/skills`），如果都不存在则回落到 `~/.agents/skills`。只想装到一个位置可用 `--target agents|claude|codex|opencode`，或用 `--dir PATH` 直接写到 `PATH/SKILL.md`。重复执行会更新旧版本，并以 JSON 返回每个目标、路径和状态（`installed`、`updated` 或 `unchanged`）。agent 也可以在运行时通过 `agentshot help --json` 和 `agentshot doctor --json` 发现这个 CLI。

当前状态：**M0–M3 完成**

- [x] `doctor`：系统、架构、签名/权限自检
- [x] `displays`：枚举显示器（points、pixel 尺寸、scale、rotation、主屏）
- [x] `windows`：枚举屏幕上的窗口（id、app、title、bounds、layer），支持 `--app` / `--title` / `--all-layers`
- [x] `capture`：主屏 / 指定显示器 / 指定窗口 / 指定区域 → PNG 和/或剪贴板，可叠加确定性标注
- [x] 标注：`--redact`（实心遮挡）、`--box`（边框）、`--arrow`（箭头）、`--text`（文字）
- [x] `annotate`：对已有图片执行同一套标注
- [x] `pick`：冻结当前显示器画面；拖拽选区或点击窗口（悬停高亮），直接进入标注编辑器
- [x] 手动标注编辑器：框选/箭头/实心遮挡/文字，支持撤销、放大预览，保存时应用标注
- [x] `menubar`：菜单栏常驻；全局热键 `⌘⇧2` 唤起选区；全屏捕获；两个入口都先进入标注编辑器，再保存 PNG/剪贴板
- [x] 统一 JSON 响应与错误格式、稳定退出码

## 构建与测试

需要 macOS 15.2+（`--rect` 依赖 `SCScreenshotManager captureImageInRect:`）、Blood 0.0.22+ 与 Xcode Command Line Tools。

```sh
cd ~/Code/opensource/agentshot
blood check
blood test
blood lint
blood build agentshot.main -o agentshot

# 可选：加入 PATH
ln -sf "$PWD/agentshot" ~/.local/bin/agentshot
```

## 用法

```sh
agentshot doctor --json                     # 权限、系统版本、可执行文件路径
agentshot displays --json                   # 显示器列表
agentshot windows --json                    # 可见窗口，按从前到后排序（默认只含 layer 0）
agentshot windows --app Safari --json       # 大小写不敏感的子串过滤
agentshot windows --title order --json
agentshot windows --all-layers --json       # 包含菜单栏、Dock 等图层

# 捕获目标（多选一；默认主屏）
agentshot capture --full --out /tmp/a.png --json
agentshot capture --display 1 --out /tmp/a.png --json
agentshot capture --window 4231 --out /tmp/a.png --json
agentshot capture --window-title "Pricing" --app Chrome --out /tmp/a.png --json
agentshot capture --app Safari --out /tmp/a.png --json          # 该 app 最前面的窗口
agentshot capture --frontmost-window --out /tmp/a.png --json
agentshot capture --rect 100,80,900,600 --out /tmp/a.png --json

# 屏幕坐标直接标注（无需手算 pixels；匹配 windows/displays/--rect 的 points）
agentshot capture --frontmost-window --out /tmp/a.png --json \
  --annotate-space screen --redact 100,80,200,60 --box 100,220,300,120 \
  --arrow 400,300,700,200 --text 420,230,"Check this" --color "#0A84FF"

# 对已有图片用 image-relative points 标注（scale = pixels per point）
agentshot annotate /tmp/a.png --annotate-space points --scale 2 \
  --box 10,10,100,40 --color 00A6FF --out /tmp/b.png --json

# 给 agent 的结构化命令/选项 schema
agentshot help --json

# 输出与附加选项
agentshot capture --full --clipboard --json                    # 只进剪贴板
agentshot capture --full --out /tmp/a.png --clipboard --json   # 同时写文件与剪贴板
agentshot capture --rect 0,0,400,200 --cursor --out /tmp/a.png --json

# 捕获时直接标注（标注坐标是输出图片的像素坐标）
agentshot capture --window 4231 --out /tmp/a.png --json \
  --redact 40,40,300,80 \
  --box 400,40,300,180 \
  --arrow 80,500,420,400 \
  --text 420,280,"Check order #1024, total" --font-size 30

# 对已有图片标注（输入支持 ImageIO 可解码的格式，输出始终是 PNG）
agentshot annotate /tmp/a.png \
  --redact 600,500,200,100 \
  --text 20,700,"中文标注：请检查" --font-size 40 \
  --out /tmp/b.png --json

agentshot annotate /tmp/a.png --box 10,10,100,100 --clipboard --json

# 交互式选区：冻结屏幕 → 拖拽选区或点击窗口 → 进入标注编辑器 → 保存 / 取消
agentshot pick --out /tmp/picked.png --json
agentshot pick --display 1 --clipboard --json

# 菜单栏常驻（前台进程，Ctrl+C 或菜单 Quit 退出）
agentshot menubar --dir ~/Pictures/agentshot

# 安装给 Claude Code / Codex / OpenCode / 通用 agent 的 skill
agentshot install-skill --target all --json
```

所有命令都接受 `--json`（无实际作用：stdout 始终是 JSON）。`help` / `--help` 与 `version` / `--version` 输出纯文本。

### 交互式选区 `pick`

- 仅在选定显示器（默认主屏）上显示覆盖层；画面在交互前冻结，所见即所得。
- **拖拽选区**：松开鼠标即进入标注编辑器（见下节）；选区小于 2×2 points 会被忽略并提示。
- **点击窗口**：鼠标悬停到普通窗口上会高亮窗口边框并显示 `App — 标题`，单击即可捕获该窗口（走 ScreenCaptureKit 单窗口捕获，忽略阴影，仅该窗口内容），然后进入同一个标注编辑器。未命中窗口的单击只响提示音，不会误判为选区。
- 在选区阶段按 `Esc` 或在编辑器按 `Esc` 都会取消整个捕获（返回 `error.code = "cancelled"`，exit `6`，不写文件）。
- 输出 JSON 与 `capture` 相同，但 `command` 为 `"pick"`：选区域时 `target.kind = "rect"`（全局 points）；点窗口时 `target.kind = "window"`，带 `window_id` / `app` / `title`。`width`/`height` 是最终带标注的 PNG 像素尺寸。
- 同样的结果总可以用非交互命令实现：`agentshot capture --rect X,Y,W,H --out ...` 或 `agentshot capture --window ID --out ...`（再 `annotate` 或直接传 `--redact` 等）。

### 手动标注编辑器

`pick` 和 `menubar` 的 `Capture Area…` / `Capture Full Screen` 捕获后会进入全屏标注编辑器：截图居中显示在深色背景上（小图按 1:1 像素展示，大图等比缩小），所有标注先在预览中实时绘制。

**底部**有可点击工具栏（避开 MacBook 顶部摄像头/刘海；当前工具红色高亮；`Save` 白色高亮；无可撤销标注时 `Undo` 置灰）：

| 工具栏按钮 | 快捷键（可选） | 作用 |
|---|---|---|
| `Select` | `V` | 选择/移动工具（手形指针）：点击已有标注选中；拖拽移动；`Box`/`Redact` 拖四角控制点缩放；`Arrow` 拖两端控制点旋转/缩放；双击文字编辑内容；`Delete` 删除选中项（文字暂不支持拖拽缩放） |
| `Box` | `B` | 矩形边框工具（红色 4 px 描边） |
| `Arrow` | `A` | 箭头工具（按住拖拽，起点为箭尾、松手处为箭头） |
| `Redact` | `R` | 不透明遮挡工具（默认 `Stripes` 斜纹 + 当前颜色；点 `Pattern: ...` 按钮切换 Solid / Stripes / Dots；永远最后绘制） |
| `Text` | `T` | 文字工具：点击定位 → 输入单行文字 → `Enter` 加入 |
| `Undo` | `⌫` / `Delete` / `⌘Z` | 撤销上一步操作（快照式：创建、删除、移动、缩放、旋转、改色、切 Pattern、改文字都可撤销；无 Redo） |
| `Save` / `Save & Copy` | `Enter` / 小键盘 `Enter` | 保存最终 PNG（带全部标注）。菜单栏流程及 `pick --clipboard` 下按钮显示为 `Save & Copy`：写文件并复制到剪贴板 |
| `Cancel` | `Esc` | 取消整个捕获，不写文件 |

- **颜色选择**：工具栏上方有 `Color` 色板（红 / 橙 / 黄 / 绿 / 蓝 / 紫 / 白，当前颜色带白色外圈）。新建的 `Box`、`Arrow`、`Text` 使用当前颜色；选中已有标注（包括文字）后点色板可直接改色；正在输入文字时点色板不会打断输入，而是立即改变这段文字的最终颜色；`Redact` 也接受色板着色（默认斜纹 + 当前颜色，不再强制全黑）；选中 Redact 或选中已有遮挡时，色板右侧出现 `Pattern: Stripes` 按钮，点击循环切换 Solid / Stripes / Dots。Solid 用纯色填充，Stripes/Dots 由所选颜色派生深色底 + 强调色图案；三种样式都逐像素不透明覆盖，不读取原图内容、也不提供模糊/马赛克。文字是**实心纯色、无描边**（系统常规字重），预览与导出 PNG 一致。
- **文字内容编辑**：`Select` 工具下双击已有文字可修改内容（输入框预填原文本，`Enter` 确认、`Esc` 取消并保留原文）；选中文字后下方提示会显示该操作。
- `Select` 模式下图片区域鼠标指针为**手形**（拖拽移动时变为闭合手形），其他绘图工具为十字准星。
- 色板上方有一行操作提示（默认提示选工具拖拽；`Select` 提示选中/拖动/改色；输入文字时提示 `Enter` 添加 / `Esc` 取消 / `⌘V` 粘贴 / `⌫` 删除）。
- 标题栏、色板、提示和工具栏都放在屏幕底部，避开顶部刘海/摄像头和系统菜单栏；截图预览顶部保留 44 pt 安全边距。
- 拖出的框/箭头/遮挡会按内部分组顺序重绘，保证**预览与最终输出一致**（`box → arrow → text → redact`）。
- 标注坐标在内部换算为**图片像素**；保存时复用与非交互 `annotate` 完全相同的 C 绘制函数，因此线宽、颜色、文字描边和遮挡语义一致。
- 文本是编辑器内自绘的单行输入，并接入 macOS 输入上下文（`NSTextInputClient`）：支持标准键盘布局和系统输入法（如微信输入法、Chime 拼音、系统拼音/日文/韩文等），候选词窗口会跟随光标位置弹出；未上屏的组字（marked text）在输入胶囊里以黄色下划线预览，上屏后进入文本；同时支持 `⌫` 删除、`⌘V` 粘贴任意 Unicode。暂不支持换行/多行、光标移动和选区。
- **变换**：`Box`/`Redact` 选中后拖四角控制点改变大小（保持对角锚点、限制最小 4px 且不出图）；`Arrow` 选中后拖首/尾两个端点即可旋转或改变长度（箭头方向自动跟随）；`Text` 目前只能移动/改色/双击改内容，暂不支持缩放，需要时删除重加即可。
- 关闭编辑器后（保存或取消）窗口直接销毁；目前不支持裁剪/马赛克或保存后重新编辑。

### 菜单栏 `menubar`

- 启动后在菜单栏添加 `agentshot` 图标，并注册全局热键 `⌘⇧2`。进程保持前台运行直到菜单 Quit / Ctrl+C。
- 菜单项：
  - `Capture Area…   ⌘⇧2`：打开 `pick` 覆盖层，选区后在标注编辑器确认，`Save & Copy` 保存 PNG 并复制到剪贴板
  - `Capture Full Screen`：捕获主屏并直接进入标注编辑器，`Save & Copy` 保存 PNG 并复制到剪贴板
  - `Reveal Last Screenshot`：在 Finder 中显示最近一次保存的文件
  - `Quit agentshot`
- 文件保存到 `--dir`（默认 `~/Pictures/agentshot/`），命名 `agentshot-YYYYMMDD-HHMMSS.png`，同秒重名自动加 `-2` 等后缀。
- 菜单栏的 `Capture Area…` 同样支持拖拽选区或点击窗口；点击窗口后会在标注编辑器里编辑该窗口截图。
- 保存成功播放系统 `Tink` 提示音；失败时 `NSBeep` 并把原因写到 stderr；编辑器里按 `Esc` 取消不提示错误。
- 截图在进入编辑器前已冻结；编辑器不修改屏幕内容，注释只画在输出图片上。
- 需要宿主进程拥有屏幕录制权限；从终端运行会复用终端（或运行 agent）的权限。

## 标注语义

标注参数在 `capture` 与 `annotate` 中完全一致，均可重复传入：

| 参数 | 含义 |
|---|---|
| `--redact X,Y,W,H` | **不透明**矩形遮挡，样式由 `--redact-style`/`--redact-color` 控制（CLI 默认仍是纯黑实心，兼容旧行为）。不提供模糊/马赛克（模糊/像素化仍可能被还原）。坐标按整像素向外扩展，保证边缘像素也完全不透明 |
| `--box X,Y,W,H` | 红色边框矩形（4 px 线宽） |
| `--arrow X1,Y1,X2,Y2` | 从 `(X1,Y1)` 指向 `(X2,Y2)` 的红色箭头（6 px 线宽 + 实心箭头），两端不能重合 |
| `--text X,Y,TEXT` | 纯色文字（默认红色，系统常规字重，**无描边**）；`(X,Y)` 是文字包围盒左上角。第二个逗号之后的内容原样保留（可包含逗号和空格），不支持换行 |
| `--font-size N` | 文字像素大小，范围 `(0, 512]`，默认 `32` |
| `--redact-style solid\|stripes\|dots` | 遮挡样式：`solid` 纯色（默认）、`stripes` 不透明斜纹、`dots` 不透明圆点 |
| `--redact-color RRGGBB\|#RRGGBB` | 遮挡颜色，CLI 默认 `000000`；条纹/圆点会从该色派生深色底 + 强调色 |

- 默认坐标是**图片像素**，原点在图片左上角，与 capture 返回的 `width`/`height` 一致。
- `capture --annotate-space screen`：标注坐标与 `windows`/`displays`/`--rect` 一致，使用**全局屏幕 points**；按目标原点与实际 `scale` 自动换算成像素（`--font-size` 也按 points 解释，默认 16pt；默认像素模式仍为 32px）。
- `annotate --annotate-space points --scale N`：坐标相对输入图片左上角，单位为 points，`--scale` 是 pixels/point（必填）。
- `--color RRGGBB|#RRGGBB` 作用于 `box`/`arrow`/`text`（默认 `FF3B30`）；遮挡用单独的 `--redact-style` / `--redact-color`（CLI 默认 `solid` + `000000`；交互编辑器默认 `stripes` + 当前色）。文字为实心纯色无描边。
- `--window-title TEXT` / `--frontmost-window` / `--app TEXT` 按 CGWindowList 前后顺序取第一个匹配的 on-screen layer-0 窗口；`--app` 可单独使用（该 app 最前面的窗口），也可与 `--window-title` 组合过滤。
- 所有 capture 响应里的 `target` 现在都带 `x`/`y`/`width`/`height`（全局 screen points），配合 `scale` 可直接做换算；输出 `width`/`height` 仍是图片像素。
- 渲染顺序固定：`--box` → `--arrow` → `--text` → `--redact`。**遮挡永远最后绘制**，不会被任何标注盖住或露出。
- `annotate` 要求至少一个标注参数；输入只读，不会修改原图；输出路径可与输入相同（原子写入）。
- 线宽和字体当前是固定的；`--text` 使用系统字体并支持中文回退。交互编辑器里 Box/Arrow/Text 可选颜色，文字为实心纯色无描边。

## 输出格式

`capture` 成功（带标注时额外出现 `annotations`）：

```json
{
  "ok": true,
  "command": "capture",
  "target": {
    "kind": "window",
    "window_id": 4231,
    "app": "Safari",
    "title": "Order #1024"
  },
  "path": "/tmp/a.png",
  "width": 2880,
  "height": 1800,
  "scale": 2.0,
  "format": "png",
  "clipboard": false,
  "sha256": "…",
  "annotations": { "redact": 1, "box": 1, "arrow": 1, "text": 1 }
}
```

`annotate` 成功：

```json
{
  "ok": true,
  "command": "annotate",
  "input": "/tmp/a.png",
  "path": "/tmp/b.png",
  "width": 2880,
  "height": 1800,
  "format": "png",
  "clipboard": false,
  "sha256": "…",
  "annotations": { "redact": 1, "box": 0, "arrow": 0, "text": 1 }
}
```

- `target.kind`：`display` | `window` | `rect`；未使用的字段会被省略。
- `width` / `height`：**图片像素**；`target` 和 `--rect` 里的坐标/尺寸是 **points**（与 `windows`/`displays` 输出一致）。
- `scale`：图片像素 / 被捕获区域的 points 宽度（Retina 通常为 2.0）。
- `path`：绝对路径；只用 `--clipboard` 时省略该字段和 `sha256`。
- `sha256`：写入文件时对 PNG 字节计算的摘要，方便后续校验。
- `annotations`：本次实际应用的标注数量；`capture` 未带标注时省略。

`pick` 成功（选区域时 `target` 是全局 screen points；点窗口时 `target` 为 `kind: "window"` 并带 `window_id` / `app` / `title`）：

```json
{
  "ok": true,
  "command": "pick",
  "target": { "kind": "rect", "x": 120.0, "y": 140.0, "width": 300.0, "height": 220.0 },
  "path": "/tmp/picked.png",
  "width": 600,
  "height": 440,
  "scale": 2.0,
  "format": "png",
  "clipboard": false,
  "sha256": "…"
}
```

取消 `pick`（不写文件）：

```json
{
  "ok": false,
  "command": "pick",
  "error": { "code": "cancelled", "message": "selection cancelled by user" }
}
```

失败（其他示例）：

```json
{
  "ok": false,
  "command": "annotate",
  "error": {
    "code": "not_found",
    "message": "input image not found: /tmp/missing.png"
  }
}
```

退出码：

| exit | `error.code` | 含义 |
|---|---|---|
| 0 | — | 成功 |
| 2 | `usage` | 参数/用法错误 |
| 3 | `permission_denied` | 缺少屏幕录制权限 |
| 4 | `not_found` | 找不到目标显示器/窗口/输入图片 |
| 5 | `capture_failed` | 捕获、解码、编码或写文件/剪贴板失败 |
| 6 | `cancelled` | `pick` 选区被用户取消 |
| 1 | `internal_error` | 其他内部错误 |

## 坐标系与单位

- 窗口和显示器枚举使用 CoreGraphics 全局屏幕坐标（points），**原点在左上角，y 向下**。
- `--rect X,Y,W,H`（capture 目标）使用同一坐标系，支持小数和负坐标；跨显示器区域由 ScreenCaptureKit 的 `captureImageInRect:` 处理（要求 macOS 15.2+）。
- 窗口捕获默认忽略阴影；`windows` 默认只列出 `layer == 0` 的窗口，并过滤掉宽高或 alpha 不为正的窗口。
- **标注参数**（`--redact` / `--box` / `--arrow` / `--text`）使用输出图片的像素坐标，可以直接配合 capture 返回的 `width`/`height` 使用。

## 权限说明

屏幕录制权限由 macOS TCC 授予调用进程的宿主：

- 从终端运行时，终端（或运行 agent 的应用）需要拥有 **Screen Recording** 权限。
- 用 `agentshot doctor --json` 查看 `screen_recording` 与 `hint`；`agentshot doctor --request --json` 会触发系统授权提示（已拒绝时需到"系统设置 → 隐私与安全性 → 屏幕录制"手动开启）。
- `annotate` 只处理本地图片文件，不需要屏幕录制权限。
- `pick` 与 `menubar` 的捕获同样需要屏幕录制权限；`menubar` 的 `⌘⇧2` 通过 Carbon `RegisterEventHotKey` 注册，不需要辅助功能权限。
- 未来打成 `.app` 分发时，权限绑定签名；本地自签名证书可以避免每次重新编译后重新授权。

## 目录结构

```
agentshot/
├── package.blood                # Blood 包与 macOS FFI 链接配置
├── install.sh                   # curl 安装脚本：校验 SHA-256，安装 latest/指定版本
├── .github/workflows/
│   ├── ci.yml                   # main / PR：check、test、lint、build
│   └── release.yml              # v* tag：构建并发布二进制、校验文件、install.sh
├── src/
│   ├── main.blood               # CLI 分发、命令处理、标注应用顺序、JSON 输出
│   ├── parse.blood              # 纯参数解析与过滤（可单测）
│   ├── model.blood              # JSON 响应/错误结构与退出码映射
│   ├── mac.blood                # C ABI 类型 + extern service + 图像句柄包装
│   ├── agentshot_tests.blood    # 纯函数与 JSON 单元测试
│   └── mac/
│       └── agentshot_mac.m      # AppKit / CoreGraphics / CoreText / ScreenCaptureKit / Carbon 桥
│                                # 含冻结画面选区覆盖层与菜单栏常驻 / 全局热键
├── assets/
│   ├── sample-editor.png        # README 示例：标注编辑器界面
│   └── sample-output.png        # README 示例：导出的标注结果
├── README.md                    # 英文 README（默认）
└── README.zh-CN.md              # 中文 README
```

## 后续路线

- **M4**：录屏、OCR（Vision）、MCP wrapper。
- 可选：`launchd` 登录自启、可配置热键、裁剪、输入光标移动/文本选区。
