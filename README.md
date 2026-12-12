<div align="center">

<img src="docs/images/hero.jpg" alt="My Daily Attention" width="100%">

# My Daily Attention

**看见你一天的注意力到底去了哪。**
不是又一个计时器：它记录真实的碎片、切换和离开，夜里用更强的模型复盘一整天，第二天早上把计划和现实的错位摆在你面前。
定位是**自我监测 + 反馈 + 计划**，再加一个替你安排时间的秘书：你只管往里丢东西，它知道你此刻的状态和手上的事，安排时间、在合适的时候提醒。

![macOS 27](https://img.shields.io/badge/macOS-27-black?logo=apple)
![Swift 6](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white)
![SwiftUI](https://img.shields.io/badge/UI-SwiftUI%20%2B%20AppKit-0A84FF)
![Local first](https://img.shields.io/badge/data-local--first-34C759)
![Tests](https://img.shields.io/badge/tests-64%20passing-34C759)

</div>

> 截图里的数据全部是合成的（`--demo`）：6 条工作线来回切换、消息见缝插针、午饭晚饭离开、计划被现实打散。这就是大多数人真实的一天。

---

## 它做什么

| | |
|---|---|
| 🧭 **桌面小组件** | 常驻桌面层的面板。左边是 00–24 点的**计划 / 实际**双轨时间轴，右边是活跃工作线：计划时长、实际时长、最长连续段、被切走的次数。 |
| 🧵 **工作线** | 最多 10 条并行的"工作线"（论文、竞赛、App、杂务……），各有颜色和"下一步"。AI 发现新主题会提议新工作线，你确认、改名或拒绝。 |
| 📋 **粘贴即整理** | ⌘V 扔进想法、链接、图片；停止粘贴 20 秒后自动整理成标题 + 类型 + 标签，并归到对应工作线。 |
| 🎞 **字幕** | 前台 App、窗口标题、浏览器标签页、打字量、截图 OCR 合成一条条"字幕"，每 20 分钟一批交给 AI 归线。你看到的字幕就是 AI 看到的。 |
| 🌙 **日梦** | 22:00 后离开电脑满 45 分钟自动触发：用深度档模型重算全天归线、对账、更新偏好档案、排明天计划（带自检），第二天早上弹出**日梦晨报**。 |
| 🎮 **休息 / 娱乐** | B 站、视频、信息流单独成一类：算"在电脑前"，但不算工作；超过 2 分钟会打断连续专注段。看视频时没有键鼠输入也不会被当成离开。 |
| 🎨 **外观** | UI 颜色、每条工作线的颜色、背景不透明度、毛玻璃，都能调。 |
| ↕️ **翻日** | 时间轴滚到顶 / 底继续拉，带橡皮筋阻力和触感反馈，松手切到前一天 / 后一天。 |

<table>
<tr>
<td width="50%"><img src="docs/images/widget.jpg" alt="小组件"><br><sub><b>小组件</b>：实际轨道是一根"条形码"——这一天被切成了 55 次。</sub></td>
<td width="50%"><img src="docs/images/report.jpg" alt="日梦晨报"><br><sub><b>日梦晨报</b>：计划 3 小时给论文，实际 104 分钟、被切成 14 段。</sub><br><br><img src="docs/images/subtitles.jpg" alt="字幕"><br><sub><b>字幕</b>：每一段都有 App、标题、打字速度和归属的工作线。</sub></td>
</tr>
</table>

## 隐私模型

- **本地优先**：所有原始记录（窗口片段、截图、OCR 文字、粘贴内容）只存在 `~/Library/Application Support/MyDailyAttention/` 的 SQLite 里。
- **上传的只是文字**：送给模型的是字幕文本；只有日梦复盘会附带少量代表性截图（长边 ≤ 1280）。每次调用的输入输出都完整存档，可以随时翻看 AI 看到了什么。
- **截图排除**：密码管理器、钥匙串、银行和支付 App / 网站、无痕窗口一律不截；**只要屏幕上出现**被排除的窗口（不止前台）就跳过。可以在设置里追加自己的排除列表，或一键暂停。
- **密钥与口令**：在 Mac 菜单栏打开「密钥与口令」，可添加、更换或移除 DeepSeek API 密钥和手机中转口令。沿用 macOS 钥匙串，移除只影响本机。设置了 `MDA_DEEPSEEK_API_KEY` 或 `MDA_RELAY_TOKEN` 时，对应项由环境变量提供，只读。手机网页另用浏览器本地存储保存口令。
- **不碰你的 Codex**：调用 codex CLI 时使用 `--ephemeral --ignore-user-config -s read-only`，不写会话历史、不继承你的配置、不能改文件；同一时间只跑 1 个进程。

## 架构

```
┌───────────── App (SwiftUI + AppKit) ─────────────┐
│ WidgetPanel · DayTimeline · ReportWindow · …      │
│ ActivityRecorder · Screenshotter · PasteReader    │
└───────────────────────┬──────────────────────────┘
                        │
┌──────────────── MDACore (Swift package) ─────────┐
│ 原始层  entries · activity_segments · screenshots │  只追加
│ 推导层  attributed_runs · plan_blocks (+derivation)│  带版本，可重算
│ 记忆层  spheres · next_steps · profile_facts ·    │
│         daydream_reports                         │
│                                                  │
│ LLMTask ──► LLMRunner ──► LLMBackend (codex CLI)  │  每次调用存档
│ JobQueue（持久化、按优先级、单并发）               │
│ Scheduler（防抖粘贴 / 20 分钟字幕 / 日梦 / 清理）   │
└──────────────────────────────────────────────────┘
```

**原始记录只追加，推导结果都带版本号。** 日梦本质上就是"用更强的模型、看一整天的数据，重新推导一遍，再往前排计划"。白天的快速路径和夜里的日梦共用同一套数据和接口。设计文档见 [`design/`](design/)，背后的注意力研究笔记见 [`research/attention-research-notes.md`](research/attention-research-notes.md)。

## 构建

需要：macOS 27、Xcode 27、[XcodeGen](https://github.com/yonaskolb/XcodeGen)，以及装好的 ChatGPT.app（使用它自带的 codex CLI，并已登录）。

```bash
brew install xcodegen
```

```bash
xcodegen generate && xcodebuild -project MyDailyAttention.xcodeproj -scheme MyDailyAttention -configuration Debug -derivedDataPath build/DerivedData build
```

```bash
cd Packages/MDACore && swift test
```

**签名**：默认是 ad-hoc 签名 + 占位 bundle id，谁都能编译。但 macOS 只对稳定签名保留"辅助功能 / 屏幕录制"授权，日常使用建议用自己的证书：

```bash
cp Config/Local.example.xcconfig Config/Local.xcconfig
```

然后填入你的 `DEVELOPMENT_TEAM` 和 `MDA_BUNDLE_ID`（`Local.xcconfig` 已被 git 忽略）。

**权限**：首次运行需要在系统设置里授予 辅助功能（读取窗口标题、打字计数）、屏幕录制（截图 OCR）、自动化（读取浏览器标签页）。

## Mac 发版

在 Apple Silicon Mac 上使用上面的构建环境。版本号和构建号统一在 [Config/Version.xcconfig](Config/Version.xcconfig) 设置。每次新版本递增两项，例如从 `0.1.0 (1)` 改为 `0.1.1 (2)`，提交后在干净的工作区执行。

- `scripts/release package` 运行核心测试和钥匙串检查，生成 arm64 Release，核对版本、架构和签名，输出 ZIP 和 SHA-256 到 `build/releases/v版本号/`。
- `scripts/release tag` 重新执行打包，把最终 ZIP 的 SHA-256 写入本地附注标签，例如 `v0.1.0`。已有同名标签时停止。请保留该 ZIP 到发布完成。
- `scripts/release publish` **会公开发布**。需先登录 GitHub CLI，并确保本地标签、当前提交与 GitHub 的 `main` 指向同一提交。脚本核对 ZIP，推送该标签，创建带自动更新说明、ZIP 和校验文件的 GitHub Release。若标签已推送但上传失败，先检查 GitHub Releases 中是否有草稿。

日常发版建议在合并后从最新的 `main` 打标签。默认使用 ad-hoc 签名，打包会沿用本机可选的 `Config/Local.xcconfig`。流程不包含 Apple 公证，其他 Mac 可能阻止打开。手机端独立部署。

## 让编程智能体读 inbox

[`agent-skills/mda-inbox`](agent-skills/mda-inbox/) 是一个给编程智能体（Claude Code 等）用的 skill：只读地查 My Daily Attention 的收集箱，找到你在 Mac 上粘贴或从手机「发到 Mac」的那一条，打开它（截图、链接、文字）并接着干活。

用法举例：手机上看到一篇帖子 → 发到 Mac → 回到电脑前对智能体说「看一下我 mda 里那个讲 XX 的帖子」。

安装（软链接到 `~/.claude/skills`，`git pull` 后自动是最新版）：

```bash
agent-skills/install.sh
```

其他读取 `SKILL.md` 文件夹的智能体，把它的 skills 目录作为参数传入，例如 `agent-skills/install.sh ~/.codex/skills`。

- 需要 `sqlite3`（macOS 自带）。数据库默认在 `~/Library/Application Support/MyDailyAttention/attention.sqlite`，可用环境变量 `MDA_DB` 指定别的位置。
- 只读打开数据库，不改任何记录。也可以直接用命令行：`agent-skills/mda-inbox/mda-inbox.sh recent 15`、`search 关键词`、`show <id>`。

## 演示模式

不需要任何权限、不调用模型、不写入真实数据库：

```bash
open -n build/DerivedData/Build/Products/Debug/MyDailyAttention.app --args --demo --demo-now 21:35 --open-report --open-subtitles
```

| 参数 | 作用 |
|---|---|
| `--demo` | 内存数据库 + 合成的碎片化一天 |
| `--demo-design` | 改用设计稿里那种规整的示例日 |
| `--demo-now HH:mm` | 把演示时钟拨到某个时间（北京时间） |
| `--open-report` / `--open-subtitles` / `--open-appearance` | 启动后直接打开对应窗口 |
| `--timeline-shift N` | 时间轴切到相对今天第 N 天 |
| `--demo-stress` | 加入超长线名/下一步、同时到期的多条长提醒、模拟系统通知关闭（检查布局） |
| `--demo-size WxH` | 以固定窗口尺寸启动（不保存，不影响真实窗口位置） |

## 状态

个人项目，日常自用中。M0–M5（记录、工作线、粘贴整理、字幕归线、截图、日梦）已完成；M6"蓝带"（积累 14 天后显示你的典型专注时段）尚未开始。
