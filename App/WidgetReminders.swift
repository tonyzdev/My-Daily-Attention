import AppKit
import MDACore
import SwiftUI

/// Reminders whose time has come and that no system notification delivered (notifications off for the app),
/// all in one card: a bell header, then one 24pt row per reminder (text at 220, time, 1 小时后 / 知道了 flush right).
/// Each stays until 知道了 or 1 小时后.
struct DueRemindersCard: View {
    let model: AppModel
    let reminders: [ReminderItem]
    let now: Date
    /// Rows shown before "还有 N 条": many due at once shouldn't push everything else out of the column.
    static let shownRows = 3
    @State private var expanded = false
    var body: some View {
        let shown = expanded ? reminders : Array(reminders.prefix(Self.shownRows))
        BarredRow(color: Theme.warning) {
            HStack(spacing: Space.s1) {
                Image(systemName: "bell").font(Theme.font(.body)).foregroundStyle(Theme.warning).frame(width: WidgetGrid.icon)
                Text("到时间了").font(Theme.font(.title, .semibold)).foregroundStyle(Theme.ink).fixedSize()
                Text("\(reminders.count)").font(Theme.num(.caption)).foregroundStyle(Theme.dim).fixedSize()
                Spacer(minLength: Space.s2)
                if !model.notificationsAllowed {
                    // The explanation goes first when the header is short of room; the button stays.
                    ViewThatFits(in: .horizontal) {
                        Text("系统通知没开").font(Theme.font(.caption)).foregroundStyle(Theme.faint).lineLimit(1)
                        Color.clear.frame(width: 0)
                    }
                    Button("开启通知") { model.openNotificationSettings() }.buttonStyle(MiniButton(color: Theme.dim)).fixedSize()
                }
            }
            .frame(height: 16)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(shown) { r in DueReminderLine(model: model, reminder: r, now: now).transition(.opacity) }
                if reminders.count > Self.shownRows {
                    Button { withAnimation(Motion.snappy) { expanded.toggle() } } label: {
                        HStack(spacing: Space.s1) {
                            Text(expanded ? "收起" : "还有 \(reminders.count - Self.shownRows) 条")
                            Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                                .rotationEffect(.degrees(expanded ? 180 : 0))
                        }
                        .font(Theme.font(.caption)).foregroundStyle(Theme.dim)
                        .frame(height: 20).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).pointerStyle(.link)
                }
            }
            .padding(.leading, WidgetGrid.textX - WidgetGrid.nameX)
            .animation(Motion.settle, value: reminders.map(\.id))
        }
    }
}

/// One due reminder: the text gets the room. Its time shows when it fits; 知道了 always shows, 1 小时后 appears on hover
/// (in the space the time used), so a narrow widget doesn't spend half the row on buttons.
struct DueReminderLine: View {
    let model: AppModel
    let reminder: ReminderItem
    let now: Date
    @State private var hover = false
    var body: some View {
        let when = reminder.condition ?? Fmt.when(reminder.due, now: now)
        HStack(spacing: Space.s2) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Space.s2) {
                    Text(reminder.text).widgetContent().lineLimit(1).fixedSize()
                    Text(when).widgetContent(when: reminder.condition != nil).font(Theme.num(.caption)).foregroundStyle(Theme.faint).lineLimit(1).fixedSize()
                }
                Text(reminder.text).widgetContent().lineLimit(1)
            }
            .font(Theme.font(.body)).foregroundStyle(Theme.ink)
            .widgetHelp(reminder.text + " · " + when)
            Spacer(minLength: 0)
            if hover {
                Button("1 小时后") { model.snoozeReminder(reminder.id) }.buttonStyle(MiniButton(color: Theme.dim)).fixedSize()
                    .transition(.opacity)
            }
            Button("知道了") { model.acknowledgeReminder(reminder.id) }.buttonStyle(MiniButton(color: Theme.warning)).fixedSize()
        }
        .frame(height: 24)
        .contentShape(Rectangle())
        .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hover = h } }
    }
}
