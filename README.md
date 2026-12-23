# 专注提示 · Focus Banner

一个原生 macOS 菜单栏应用：在屏幕顶部常驻显示当前在做的目标，并为每个目标单独计时。整个应用只有一个 Swift 源文件 `FocusBanner.swift`，不依赖 Xcode 工程或第三方库。

## 功能

- **多目标并行计时**：每个目标独立开始、暂停、继续，用时自动扣除暂停时段；全部结束后开始空闲计时。
- **顶部提示条**：单目标时显示大字标题与计时；多目标时左侧显示进行中数量、右侧显示目标列表与各自用时，默认显示 3 项、可切换 5 项，超出时每 3 秒循环上滚。
- **自由摆放**：拖动提示条即可移动并记住位置，可把提示条拖到屏幕边缘只露出一部分（始终保留至少 80pt 或 25% 的可抓取区域），支持多显示器（按显示器保存，显示器断开时回退到主屏），可在菜单里「恢复顶部居中」。
- **外观调节**：提示条不透明度（40%–100%）、显示大小（70%–180%，框体与文字同比例缩放）均为连续滑块；支持鼠标穿透、在全屏空间显示。
- **暂停与继续**：可逐项或全部暂停/继续；「已完成记录」窗口保留每项完成时间与总用时。
- **单条上屏控制**：可单独隐藏某个目标而不影响它的计时，其他目标照常显示；全部隐藏时提示条显示「N 项已隐藏」与累计用时。菜单「在提示条中显示或隐藏」与 `hide-goal` / `show-goal` 命令一一对应。
- **暂时隐藏**：可隐藏 5 / 15 / 30 / 60 分钟或直到手动恢复，隐藏期间目标继续计时。
- **合盖休眠自动暂停**：电脑合盖进入休眠时自动暂停所有进行中的目标，唤醒后只恢复这些目标；原本手动暂停的目标保持暂停，休眠时段不计入用时。手动或命令行暂停/继续会清除休眠标记。
- **命令行接口**：供脚本与 Agent 调用，输出 JSON，应用运行中约 0.5 秒内同步刷新提示条。

## 安装

从 [Releases](../../releases) 下载 `专注提示-macOS.zip`，解压后把 `专注提示.app` 放进 `~/Applications`（或 `/Applications`）并打开即可。应用为本地 ad-hoc 签名，首次打开如被系统拦截，请在「系统设置 → 隐私与安全性」中允许。

开机自动启动（写入用户级 LaunchAgent，`RunAtLoad=true`）：

```bash
"$HOME/Applications/专注提示.app/Contents/MacOS/FocusBanner" --install-login-agent
```

`--enable-login-item` 会先尝试 macOS 13+ 的 `SMAppService`，失败时自动回退到同一 LaunchAgent 方案。

## 使用

点击菜单栏的准星图标：

- 管理当前目标：新增、编辑、结束、暂停/继续、全部暂停/继续；
- 调整提示条：显示开关、暂时隐藏、鼠标穿透、位置重置、不透明度、显示大小、全屏显示、多目标显示数量；
- 查看「已完成记录」。

数据保存在应用自己的 `UserDefaults`（bundle id：`local.workbuddy.focusbanner`）。

### 命令行

```bash
BIN="$HOME/Applications/专注提示.app/Contents/MacOS/FocusBanner"

"$BIN" list                    # 进行中的目标、各自用时与暂停状态；无目标时含 idleSeconds
"$BIN" add 写周报              # 新增目标并开始计时
"$BIN" done <序号|id>          # 结束目标，返回该目标用时
"$BIN" rename <序号|id> 新标题 # 修改目标标题，保留原计时
"$BIN" pause <序号|id|all>     # 暂停
"$BIN" resume <序号|id|all>    # 继续
"$BIN" hide-goal <序号|id|all>   # 从提示条隐藏指定目标，不影响计时
"$BIN" show-goal <序号|id|all>   # 在提示条恢复显示指定目标
"$BIN" history [条数]          # 已完成记录
"$BIN" hide [分钟]             # 隐藏提示条：不填则直到 show；填分钟数则暂时隐藏
"$BIN" show                    # 立即显示提示条
"$BIN" status                  # 查看提示条显示设置
"$BIN" opacity <40-100>        # 提示条不透明度
"$BIN" size <70-180>           # 提示条与字体大小
"$BIN" click-through <on|off>  # 鼠标穿透
"$BIN" fullscreen <on|off>     # 在全屏空间显示
"$BIN" rows <3|5>              # 多目标显示数量
"$BIN" reset-position          # 恢复顶部居中
"$BIN" help                    # 查看用法
```

成功时向标准输出打印 JSON（退出码 0），失败时向标准错误打印中文原因（退出码 1）且不修改任何目标。应用未运行时命令照常可用，改动在下次启动时生效。

### WorkBuddy 技能

`skills/focus-banner/SKILL.md` 是配套的 WorkBuddy 技能说明，复制到 `~/.workbuddy/skills/focus-banner/` 后即可用自然语言（「开始做 X」「X 搞完了」「先全停」等）驱动上面的命令。

## 从源码构建

需要 macOS 12+ 与 Xcode 命令行工具（`swiftc`）。应用包结构为 `专注提示.app/Contents/{Info.plist, MacOS/FocusBanner}`：

```bash
swiftc -O FocusBanner.swift -o "专注提示.app/Contents/MacOS/FocusBanner"
codesign --force --sign - "专注提示.app"
```

自检（需在 `.app` 包内运行，覆盖计时、暂停/休眠暂停、布局、缩放、隐藏、命令行等）：

```bash
"专注提示.app/Contents/MacOS/FocusBanner" --self-test
```

## 说明

- 合盖休眠按系统休眠通知处理：若接着外接显示器和电源进入合盖模式，系统并未休眠，目标会继续计时。
- 提示条的显示设置（隐藏、透明度、大小、位置、行数等）既可在菜单里调整，也可用对应命令行修改，应用运行中约 0.5 秒内生效。
- 菜单操作与命令行同时写入时，后写入的一方会覆盖先写入的一方。
