import Testing
@testable import MDACore

@Suite struct LarkNavigationTests {
    @Test func tabWithOnlyAccessibilityDescription() {
        let tab = LarkNavigation.tabLabel(title: "", value: nil, description: " 消息 ")
        #expect(tab == "消息")
        #expect(LarkNavigation.label(tab: tab, chat: "A") == "会话：A")
        #expect(LarkNavigation.label(tab: tab, chat: "B") == "会话：B")
        #expect(LarkNavigation.label(tab: tab, chat: nil) == nil)
    }

    @Test func tabSwitchDoesNotReuseChat() {
        #expect(LarkNavigation.label(tab: "日历", chat: "A") == "日历")
        #expect(LarkNavigation.label(tab: "Messenger", chat: "B") == "会话：B")
        #expect(LarkNavigation.label(tab: nil, chat: "B") == "会话：B")
        #expect(LarkNavigation.label(tab: nil, chat: "  ") == nil)
    }

    @Test func titleAndValueTakePrecedence() {
        #expect(LarkNavigation.tabLabel(title: "消息", value: "A", description: "B") == "消息")
        #expect(LarkNavigation.tabLabel(title: " ", value: "Messenger", description: "B") == "Messenger")
        #expect(LarkNavigation.tabLabel(title: nil, value: nil, description: "") == nil)
    }

    @Test func clickOrExpiryInvalidatesLiveNodes() {
        #expect(LarkNavigation.canReuse(age: 2, timeSinceClick: 3))
        #expect(!LarkNavigation.canReuse(age: 2, timeSinceClick: 1))
        #expect(!LarkNavigation.canReuse(age: 30, timeSinceClick: 50))
        #expect(!LarkNavigation.canReuse(age: -1, timeSinceClick: 10))
    }
}
