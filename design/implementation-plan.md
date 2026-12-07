# My Daily Attention · 实现计划（v2）

依据：`design/product-decisions.md`（产品决策）、`design/merged.html`（界面）。
v2 根据你的反馈改了四处：codex 调用不能干扰 Codex App；模型改用 6.2 代；MVP 包含 M1–M5；架构从第一天起就按 M5 设计。

## 已定（你确认过的）

- **MVP = M1–M5 全部**，M6 蓝带要等积累 14 天数据才能显示，放在最后。
- **模型**：日梦用 `gpt-6.2-astra`（高档思考）；快速整理和字幕归线用 `gpt-6.2-sol`（低档）。两档都可以在设置里改。
  实测（每个只跑了一次）：快速档 7 秒，日梦档 6 秒（低思考档位）。
- 用 "Apple Development" 证书签名，只在本机用，不公证、不上传。

## codex 调用：怎么做到不干扰你的 Codex App

已实测确认：
- 要用 ChatGPT.app 自带的 CLI（`/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex`，0.174）。`~/.codex/packages/…` 里那个旧版 0.160 不认 6.2 的模型。
- 用户自己的 `~/.codex/config.toml` 可能开了全权限沙箱、通知钩子、MCP 服务器和 priority 服务档，这些都不能让 App 的调用继承。

做法：

| 可能的干扰 | 措施 |
|---|---|
| 调用出现在 Codex App 的历史会话里 | `--ephemeral`：不写会话文件 |
| 继承你的配置：全权限沙箱、通知钩子、MCP、priority | `--ignore-user-config`；模型、思考档位和 `--search` 全部在命令行显式传入 |
| 改动文件或执行命令 | `-s read-only`；工作目录设在 App 自己的临时目录，不在你的项目里 |
| 登录凭据冲突 | 共用 `~/.codex/auth.json`，不复制。复制刷新令牌会导致令牌被"重复使用"而失效|
| 抢占额度 | 无法完全避免，因为用的是同一个账号的额度。App 同时只跑 1 个 codex 进程；设置页显示今天调用了多少次、上传了多少张；有一个"暂停 AI"开关 |
| ChatGPT.app 升级导致 CLI 路径或版本变化 | 启动时检查路径和版本，找不到就在小组件上提示，不静默失败 |

## 架构：第一天就按 M5 设计

原则：**原始记录只追加、不修改；推导结果都带版本号，可以重算。**日梦本质上就是"用更强的模型、看一整天的数据，重新推导一遍，再往前排计划"。只要白天的快速路径和夜里的日梦共用同一套数据和接口，M5 就是在已有结构上加一种任务，而不是返工。

**三层数据**
1. **原始层**（只追加）：粘贴内容 `entries`、活动片段 `activity_segments`、截图 `screenshots`（含 OCR 文字）、字幕批次原文 `subtitle_batches`。
2. **推导层**（带 `derivation_id`）：连续段和归线 `attributed_runs`、计划块 `plan_blocks`、每日统计。每个 derivation 记录是谁产生的（规则、快速档、日梦）、用的哪个提示词版本。日梦重算的结果覆盖白天的结果，旧版本保留。
3. **记忆层**：工作线 `spheres`、你写的下一步 `next_steps`、偏好档案 `profile_facts`（带置信度和证据，证据链接到原始层）、晨报 `daydream_reports`。快速整理从第一天起就读偏好档案，日梦负责写。

**统一的 AI 任务抽象**
- `LLMTask` 协议：输入、输出类型（Codable），JSON Schema，档位（fast / deep），提示词版本。具体任务：`QuickTidy`（粘贴整理）、`SubtitleAttribution`（字幕归线）、`KeyframeDescribe`（看关键帧）、`Daydream`（拆成几个子任务：重算归线、对账、更新偏好、排计划、写晨报）。
- `LLMBackend` 协议，第一个实现是 `CodexCLIBackend`。以后要换后端时，只换这一层。
- **每次调用都存档**：输入、输出、模型、耗时、提示词版本都写进 `llm_calls` 表和文件。这就是日梦要保存的"决策过程"，白天的调用也一样留痕。
- **持久化任务队列**：带优先级（粘贴 > 字幕 > 日梦），进程重启或电脑睡眠后能继续；只并发 1 个。

**统一的触发器**：粘贴后 20 秒防抖、每 20 分钟一批字幕、日梦（22:00 后离开满 45 分钟，或手动触发）、截图清理。都放在同一个调度器里，电脑睡眠期间错过的会补跑。

**计划块带来源**：`ai_quick`（白天快速档排的）、`daydream`（日梦排的）、`user`（你拖动改过的）。你改过的块，AI 不会覆盖。

## 技术选型

- Swift 6 + SwiftUI，Xcode 27.2，目标 macOS 27；用 XcodeGen 的 `project.yml` 生成工程。
- SQLite 用 GRDB.swift。数据放在 `~/Library/Application Support/MyDailyAttention/`。
- 不开 App Sandbox：需要读其他 App 的窗口、调用 AppleScript、启动 codex 子进程。

## 模块

| 模块 | 做什么 | 系统能力 |
|---|---|---|
| WidgetWindow | 贴在桌面层的 NSPanel，所有桌面空间可见；拖动、缩放、调不透明度；菜单栏图标；开机自启；专注块时收起成一条 | NSPanel、MenuBarExtra、SMAppService |
| TimelineView | 竖向时间轴：刻度、计划/实际双轨、白线（以及之后的蓝带）、红色箭头指向北京时间的现在 | SwiftUI Canvas，时区 Asia/Shanghai |
| SphereStore | 工作线：活跃区最多 3 条、搁置区、AI 提议后由你确认、拖动互换 | — |
| Inbox | 粘贴文本、链接或图片后入队，防抖合并 | NSPasteboard、拖放 |
| ActivityRecorder | 前台 App、切换桌面空间、焦点窗口标题、ego lite 标签页的标题和网址、空闲秒数 | NSWorkspace、AX API、NSAppleScript、CGEventSource |
| Screenshotter | 定时截屏、去重、HEIC、OCR、排除清单、暂停快捷键、原图 7 天后删除 | ScreenCaptureKit、Vision |
| SubtitleBatcher / KeyframePicker | 生成字幕批次；选关键帧并缩到长边 1280 像素；计数 | — |
| Daydream + MorningReport | 日梦子任务流水线；第二天第一次回到电脑前展开晨报 | — |
| Settings / Onboarding | 各项参数、两档模型、用量、"暂停 AI"开关；权限引导（辅助功能、屏幕录制、自动化） | — |

## 里程碑

每步结束时我自己验收：能编译、相关单元测试通过、实际运行 App 查看界面和数据库。

- **M0 骨架**：工程、三层数据表和迁移、`LLMTask`/`LLMBackend`/任务队列/调用存档、调度器。
  验收：一个 `QuickTidy` 冒烟调用通过队列跑完；确认 Codex App 的历史里看不到这次调用。
- **M1 小组件和时间轴**：先用假数据。
  验收：截图对照 `merged.html`；切换桌面空间、全屏 App 后小组件仍在。
- **M2 粘贴整理**：QuickTidy，链接用 `--search` 读取、图片用 `-i` 传入；工作线提议和确认；活跃区/搁置区。
  验收：粘贴文字、arXiv 链接、图片各一条；连续粘贴 5 条只调用一次 codex。
- **M3 活动采集和字幕归线**。
  验收：我实际用 30 分钟（切换全屏 App、用 ego lite），检查片段和归线是否合理。
- **M4 截图**。
  验收：跑 1 小时，统计截图数、去重后数量、上传数；确认 1Password 打开时没有截图。
- **M5 日梦和晨报**。
  验收：用 M3/M4 期间的真实数据手动触发一次，记录耗时，检查对账、偏好档案更新、第二天计划和决策过程存档。
- **M6 蓝带**：先用合成数据测试，真实数据满 14 天后才显示。

## 风险

- **读完整论文**：`--search` 能否读完整的 arXiv PDF 还没测过。读不全的话，改为 App 自己下载，把文字交给 codex。
- **桌面层窗口**：可能点不到，或被"显示桌面"手势藏起来。M1 先验证，不行就改用普通浮动层，加一个"沉到底层"的开关。
- **日梦耗时**：astra 在高档思考下处理一整天的数据要多久不知道，M5 第一次运行时实测。

## 执行方式

计划确认后，我开一个新会话按里程碑执行，我在这里监督：对照计划检查它的 diff 和运行结果，每完成一个里程碑向你汇报一次。
