# macOS 设计系统

入口在 [App/DesignSystem](../App/DesignSystem)。普通页面用 `Theme` 和 `Space`，外观设置用 `ThemeStore`。

## 新增界面

- 窗口根视图用 `.themedPanel()`，弹出层用 `.themedPopover()`，内容卡片用 `.cardSurface()`。用 `Space.s1`、`.s2`、`.s3`、`.s4`、`.s6` 表达 4、8、12、16、24 点间距。
- 正文用 `Theme.font(.body)`，辅助说明用 `Theme.font(.caption)`，时间和计数用 `Theme.num`，大数字用 `Theme.stat()`。文字层次依次为 `ink`、`dim`、`faint`。
- 文字按钮用 `DashboardButtonStyle`，小胶囊用 `MiniButton`。每个按钮独立处理悬浮和按下，禁用时关闭指针反馈，开启减少动态效果时取消悬浮动画。
- 项目标识和用时走 `Theme.sphere(card.colorToken)`。选中底色用 `Theme.selection`，主要操作用 `accent`，运行和完成用 `success`，提醒用 `warning`，异常用 `error`，时间轴的现在标记专用 `now`。

## 修改主题

[Palettes.swift](../App/DesignSystem/Palettes.swift) 定义内置色值。工作线先取用户固定的系列或主题推荐系列，再按界面明暗选择色板。当前主题的自定义颜色优先。主题 ID 和 ColorToken 原始值用于持久化，改显示名时保留它们。

工作线编号按 s1 到 s12 排列。s4 留给待确认与搁置，s5 留给休闲。活跃分配顺序由 MDACore 的 SphereStore.activeColors 决定。未知编号使用弱文字色。晨报保存编号，渲染时按当前主题解析。

[ThemeStore.swift](../App/DesignSystem/ThemeStore.swift) 在主线程管理外观偏好。时间轴在 SwiftUI 计算 body 时创建 [TimelineStyle](../App/DesignSystem/TimelineStyle.swift) 快照，Canvas 绘制时只读该帧的样式。

## 检查

从仓库根目录运行

```sh
mkdir -p build
swiftc -swift-version 6 App/DesignSystem/*.swift Tests/PaletteCheck.swift -o build/palette-check
build/palette-check
```

检查覆盖内置颜色与纯色背景的对比度、工作线和状态独立性、旧偏好读取及重置。毛玻璃、桌面透色、自定义颜色和悬浮效果另在原生窗口复验。
