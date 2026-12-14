<div align="center">

<img src="docs/images/hero.jpg" alt="My Daily Attention" width="100%">

# My Daily Attention

**看见一天的注意力去了哪里，决定接下来什么值得做。**

MDA 根据电脑活动估计各个项目的投入，结合你写下的目标和待办提出时间建议。你可以采纳、跳过、纠正归属，或告诉它某个项目正在等待结果。

![macOS 27](https://img.shields.io/badge/macOS-27-black?logo=apple)
![Swift 6](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white)
![SwiftUI](https://img.shields.io/badge/UI-SwiftUI%20%2B%20AppKit-0A84FF)
![Local first](https://img.shields.io/badge/data-local--first-34C759)


</div>

> 截图里的数据全部是合成的（`--demo`）：6 条工作线来回切换、消息见缝插针、午饭晚饭离开、计划被现实打散。这就是大多数人真实的一天。

---

## 从哪里开始

先看小组件顶部的下一项，点「全部」查看余下安排。打开晨报不会自动接受建议。右键工作线设置目标与等待项，右键字幕修正时间归属。今天的输入框也可以直接输入「刚才 10 分钟算休息」。

[使用说明、计算口径与迁移规则](design/attention-decisions.md)

## 它做什么

| | |
|---|---|
| 🧭 **桌面小组件** | 常驻桌面层的面板。左边是 00–24 点的**计划 / 实际**双轨时间轴，右边是活跃工作线：计划时长、实际时长、最长连续段、被切走的次数。 |
| 🧵 **工作线** | 最多 10 条并行的"工作线"（论文、竞赛、App、杂务……），各有颜色和"下一步"。AI 发现新主题会提议新工作线，你确认、改名或拒绝。 |
| 📋 **粘贴即整理** | ⌘V 扔进想法、链接、图片；停止粘贴 20 秒后自动整理成标题 + 类型 + 标签，并归到对应工作线。 |
| 🎞 **字幕** | 前台 App、窗口标题、浏览器标签页、打字量、截图 OCR 合成一条条"字幕"，分批交给 AI 归线。你看到的字幕就是 AI 看到的。 |
| 🌙 **日梦** | 默认按北京时间自然日统计。零点后趁离开时复盘昨天，错过时在恢复使用后补做。根据常用电脑时段拟定计划，晨报展示复盘范围。 |
| 🎮 **休息 / 娱乐** | B 站、视频、信息流单独成一类：算"在电脑前"，但不算工作；超过 2 分钟会打断连续专注段。看视频时没有键鼠输入也不会被当成离开。 |
| 🎨 **外观** | UI 颜色、每条工作线的颜色、背景不透明度、毛玻璃，都能调。 |
| ↕️ **翻日** | 时间轴滚到顶 / 底继续拉，带橡皮筋阻力和触感反馈，松手切到前一天 / 后一天。 |

<table>
<tr>
<td width="50%"><img src="docs/images/widget.jpg" alt="小组件"><br><sub><b>小组件</b>：实际轨道是一根"条形码"——这一天被切成了 55 次。</sub></td>
<td width="50%"><img src="docs/images/report.jpg" alt="日梦晨报"><br><sub><b>日梦晨报</b>：计划 3 小时给论文，实际 104 分钟、被切成 14 段。</sub><br><br><img src="docs/images/subtitles.jpg" alt="字幕"><br><sub><b>字幕</b>：每一段都有 App、标题、打字速度和归属的工作线。</sub></td>
</tr>
</table>

## 菜单栏与运行看板

- 左键点菜单栏图标，打开或唤回「运行概览」。用两个开关独立控制记录与 AI，点状态行进入对应设置。点时间或按 ⌘R 刷新。关闭窗口不退出应用。
- 右键或按住 Control 点击，分别暂停或恢复记录、AI 处理，也可以打开设置或退出。
- 截图、AI 调用和上传图片按当前一天的划分统计，AI 调用合计两个服务的请求，包含失败和重试。「当前排队」只计等待执行的任务。「更多操作」下的最近活动显示各类任务的最新结果，最多三条。
- 在「记录与截图」查看权限、打开字幕或添加剪贴板内容。在「AI 模型」立即归线，在「晨报与日梦」看晨报或手动运行日梦。

## 时间轴怎么读

单击工作线卡片即可突出「估计」栏里的对应时段，再点一次或点「恢复全览」退出。悬停不切换，右键今天的卡片可打开「项目记忆与 Agent」。翻日会清除高亮。

「估计」栏统一使用等宽直角条。每段左右同色，颜色对应右侧卡片，连续投入越久颜色越实（30 分钟达到原色），灰阶表示没有对应卡片的活动，斜纹表示离开。点击「估计」可在「按工作线」和「按活动类型」之间切换。同一段沟通可以有工作线归属，两个视图分别统计，不能相加。

## 并行项目怎么跟

在看板右下角打开「更多操作」，点「项目记忆与 Agent」，或右键今天的工作线。选中工作线，点「关联目录」，选 Codex 或 Claude Code 会话实际使用的目录。同一个项目用到多个 worktree 时可以多选。无需关联目录也能使用项目记忆。

![工作线与 Agent，合成数据](docs/images/project-desk.png)

- **看任务**。优先看待决事项，右键会话标题可复制标识。需要答复时回到原会话处理。
- **留下决定**。点「整理为记录」可改写摘录，选进展、决定或阻塞，再点「记下」。日梦提出的草稿也要核实后才进入项目记忆。「已解除」和「不再采用」保留历史，后续排程不再引用这条记忆。
- **控制打扰**。有需要时，小组件和菜单栏会一起提示。可以稍后看、点「知道了」，或开启安静模式。详见[状态判断与数据范围](design/attention-decisions.md#项目记忆与-agent)。

## 日期与用机规律

「晨报与日梦」中可选择「自然日 · 智能」。没有手动指定日期模式时，新版默认使用它。明确选过定时或旧清醒期的设置予以保留。旧版报告按实际覆盖区间显示，旧记录不改写。

- 北京时间零点切日。跨午夜的活动按实际重叠时间分别统计，跨日的状态声明仍然有自己的有效期。
- 智能模式从本机最近 14 天学习使用电脑的时段。缺少记录不会被算作休息。相似离开样本足够且时长接近时才估计返回时间，估计不会触发提醒。
- 日梦默认只自动复盘已经结束的日期。需要即时回顾时仍可手动运行。「睡醒后」提醒等待可靠的返回迹象，作息不规律时可在日梦设置里点「我睡醒了，开始计时」。计时按实际在电脑前的时间累计。

## 自定义模型连接

在设置的「AI 模型」页点「添加 OpenAI 兼容连接」。填入服务商提供的 Base URL、API Key 和模型 ID。地址应包含服务商要求的路径，例如 `https://example.org/v1`。也可以粘贴完整的 `/chat/completions` 地址。本机服务可用 `http://127.0.0.1:11434/v1`，无鉴权时留空密钥。远程服务要求 HTTPS，不跟随重定向。

「获取模型列表」是可选操作。快速档必填，日梦档留空时使用快速档。测试只发送合成数据，验证 Chat Completions 与 JSON 输出。允许图片时另发合成图片，只有测试通过的模型才接收图片。实际任务还可能包含窗口标题、网址、OCR、粘贴内容及相关记录，请只选择可信服务。密钥按连接和地址分开加密存储，更换地址需要重新填写。

勾选「保存后设为默认连接」或在「默认连接」中切换。按任务分配的连接优先，选「跟随默认」即可恢复。切换作用于后续调用，包括排队中的任务，不会因请求失败自动改投其他服务。现有 Codex 和 DeepSeek 设置继续有效。仅支持 Chat Completions 兼容协议，不需要安装额外运行时。

## 改时间与暂缓

点「改时间」后直接说你的要求，点「交给 AI」。AI 会结合这条待办最近五轮对话、安排、空档和个人偏好，判断现在是否适合提出建议。AI 暂停或失败时保留原话，不按关键词猜测。底部「待办」里可以查看判断依据、补充条件或重试。已确认的时间盒保留。

「等条件」会在合适时机交给 AI 复核。复核时间不等于预约。依赖工作线完成时会核对完成记录。外部事件需要你提供证据，例如补充对方已经回复。「手动恢复」只在你再次改时间后处理。「待补充」可以直接回答 AI 的问题。

工作线列表的定位箭头只在当前卡片露出不足 75% 时显示。窗口足够高时不显示。

## 使用回顾与主动建议

在状态看板打开「使用回顾」，可查看、开启或清空本机交互计数。只保存最近 28 天的每日次数。排程会另行汇总你已经做出的采纳、跳过等选择，分别学习你愿意处理建议的时间和选择的任务时间。模型收到的是汇总规律，不读取计数文件。

自然日智能模式的自动晨报先保存草稿，展示后才把仍然可行的建议放入日程。未采纳的待办会暂缓重复推荐，手动改时间可以解除。详见[使用回顾与排程偏好](design/attention-decisions.md)。

## 隐私模型

- **本地优先**：原始记录在 `~/Library/Application Support/MyDailyAttention/` 下，截图和收集箱图片分别存在 `screenshots/` 和 `inbox/`，OCR 文字与文件路径存在 SQLite 中。
- **模型输入**：包括字幕、已确认项目记忆和待办等文字。Codex 和 DeepSeek Flash 会接收压缩图片（JPEG，长边 ≤ 1280 像素）。快速档处理关键帧（每批最多 4 张）和收集箱图片，日梦档复盘时接收最多 6 张代表性截图。两档独立判断，DeepSeek Pro 和未识别的 DeepSeek 模型只接收文字，跳过关键帧分析。旧设置中的 `deepseek-chat` 自动使用 `deepseek-flash`。DeepSeek 的链接仍由本机读取。
- **截图排除**：密码管理器、钥匙串、银行和支付 App / 网站、无痕窗口一律不截；**只要屏幕上出现**被排除的窗口（不止前台）就跳过。可以在设置里追加自己的排除列表，或一键暂停。
- **密钥与口令**：在看板左下角的「设置」中打开「密钥与口令」，可添加、更换或移除 DeepSeek API 密钥和手机中转口令。凭据使用 AES-GCM 加密，保存在应用数据目录的 `Credentials` 中，加密后的随机密钥单独保存在 `~/.local/share/MyDailyAttention`。目录权限为 0700，文件为 0600。更新后在同一台 Mac、同一登录账号下自动读取。安全边界是登录账号的文件权限，能读取两处文件并获得设备和账号标识的程序也可解密。换机后请重新添加。旧版用户请分别点「从旧钥匙串导入」（可能弹出一次系统授权），或直接添加。完成前对应功能缺少凭据。启动时不访问旧钥匙串，移除本机副本也不会删除旧条目。设置了 `MDA_DEEPSEEK_API_KEY` 或 `MDA_RELAY_TOKEN` 时，对应项由环境变量提供，只读。手机网页另用浏览器本地存储保存口令。
- **本机会话读取可选**：关联后按工作目录筛选本地会话，状态识别不调用模型，不会向会话发消息。
- **模型调用隔离**：调用 codex CLI 时使用 `--ephemeral --ignore-user-config -s read-only`，不写会话历史、不继承你的配置、不能改文件；同一时间只跑 1 个进程。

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

## 小组件内容模糊

在「设置 → 桌面小组件」打开「模糊小组件内容」，可柔化工作线标题、下一步、待办、提醒和最近记录，时间、进度与操作按钮保持清晰。默认关闭，选择保存在本机。这个开关只影响小组件的显示，编辑输入、独立的字幕和项目窗口仍可能显示原文。记录和截图规则不变。

## 版本与更新

在菜单栏打开「设置」，底部显示当前版本和构建号。「检查更新」可手动下载、安装并重启。首次使用此功能前，v0.3.3 及更早版本的用户需要从 [GitHub Releases](https://github.com/tonyzdev/My-Daily-Attention/releases/latest) 手动安装一次含更新功能的官方版。

官方版默认在运行时每天检查一次正式版，可关闭。勾选「自动下载并安装」后，新版可在后台下载并在退出时安装。更新清单和安装包均由 [Sparkle](https://sparkle-project.org/documentation/) 验签。普通用户无需配置 GitHub 账号或密钥。请把应用放在可写的应用程序目录，再从那里启动。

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

**本地构建签名**。直接使用 Xcode 构建时默认采用临时签名，每次编译后系统可能要求重新授权。日常开发可以配置自己的证书。

```bash
cp Config/Local.example.xcconfig Config/Local.xcconfig
```

然后填入你的 `DEVELOPMENT_TEAM` 和 `MDA_BUNDLE_ID`（`Local.xcconfig` 已被 git 忽略）。

**构建身份**：正式版保留原标识。Debug 使用「开发版」和独立的 `.Dev` 标识。预览构建请在 Debug 下加 `MDA_VARIANT=Preview`，显示「预览版」并使用 `.Preview` 标识。正式版第一次有提醒到期时才自动申请通知，开发版和预览版仅在手动点击时申请。

**权限**：在「设置 → 记录与截图 → 系统权限」点「请求授权」，可分别申请辅助功能（读取窗口标题、打字计数）、屏幕录制（截图 OCR）和自动化（先启动 ego lite，再申请读取标签页）。若没有弹窗或曾拒绝，点对应行的「系统设置」手动开启。录屏开关已开启时，先退出并重新打开应用。如果仍显示「未允许」，点「修复录屏权限」，再按系统提示手动允许。修复只重置当前应用的录屏授权。通知权限用于发送提醒，也可以在这里查看和管理。

## Mac 发版

在 Apple Silicon Mac 上使用上面的构建环境。版本号和构建号统一在 [Config/Version.xcconfig](Config/Version.xcconfig) 设置。每次新版本递增两项，例如从 `0.1.0 (1)` 改为 `0.1.1 (2)`，提交后在干净的工作区执行。

- `scripts/release package` 运行核心测试和本地凭据检查，生成 arm64 Release，核对版本、架构和签名，输出 ZIP 和 SHA-256 到 `build/releases/v版本号/`。
- `scripts/release tag` 重新执行打包，用本机钥匙串中的 Sparkle 签名密钥签署 ZIP 及更新清单，验证签名后将两份文件的 SHA-256 写入本地附注标签，例如 `v0.1.0`。已有同名标签时停止。请保留 ZIP 和 XML 原件到发布完成。
- `scripts/release publish` **会公开发布**。需先登录 GitHub CLI，并确保本地标签、当前提交与 GitHub 的 `main` 指向同一提交。脚本核对 ZIP 和签名清单，推送该标签，创建带更新说明、ZIP、校验文件和 `appcast-<Bundle ID>.xml` 的 GitHub Release。若标签已推送但上传失败，先检查 GitHub Releases 中是否有草稿。

官方包沿用 `com.example.MyDailyAttention`，发布前检查本机签名覆盖。自定义 Bundle ID 会使用独立的清单地址，仅能接收为该 ID 发布的版本。Sparkle 使用构建号判断新旧，每次发版须递增。Sparkle 更新签名使用钥匙串账户 `tonyzdev.MyDailyAttention.updates`，公钥在 `project.yml`。换发版机须安全迁移原密钥，避免旧客户端无法验签。发布后从 GitHub 最新正式版下载地址复验清单和 ZIP，与附注标签中的两个摘要对照。

从 0.3.6 起，正式发版使用固定的项目自签名证书。首次从临时签名升级时可能需要重新授权。若系统开关已开但录屏仍不可用，可使用「设置 → 记录与截图 → 修复录屏权限」。自签名不包含 Apple 公证，其他 Mac 可能阻止打开。手机端独立部署。

`scripts/sign-release` 负责正式包签名。发版机可在钥匙串中安装原代码签名身份，或提供本机可执行程序 `~/.config/mydailyattention/sign-release`，接收证书 SHA-1 指纹和应用路径两个参数，使用该身份签名。签名前应检查本机的 `Config/Local.xcconfig`，确保没有覆盖正式标识。打包和发布前均核验完整签名、证书 SHA-256、应用标识和代码身份要求，并拒绝允许调试器附加的包。换发版机时须分别迁移原证书及私钥和 Sparkle 更新密钥。请勿提交私钥、密码或签名凭据。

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
| `--open-menu` | 启动后打开运行看板 |
| `--demo --selftest-dashboard` | 检查看板切页、快捷菜单操作和窗口重开，加 `--compact-dashboard` 检查最小尺寸 |
| `--demo-design` | 改用设计稿里那种规整的示例日 |
| `--demo-now HH:mm` | 把演示时钟拨到某个时间（北京时间） |
| `--open-report` / `--open-subtitles` / `--open-appearance` | 启动后直接打开对应窗口 |
| `--timeline-shift N` | 时间轴切到相对今天第 N 天 |
| `--demo-stress` | 加入超长线名/下一步、同时到期的多条长提醒、模拟系统通知关闭（检查布局） |
| `--demo-size WxH` | 以固定窗口尺寸启动（不保存，不影响真实窗口位置） |

## 状态

个人项目，日常自用中。M0–M5（记录、工作线、粘贴整理、字幕归线、截图、日梦）已完成；M6"蓝带"（积累 14 天后显示你的典型专注时段）尚未开始。
