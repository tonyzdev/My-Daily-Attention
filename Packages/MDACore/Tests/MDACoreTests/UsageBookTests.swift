import Foundation
import Testing
@testable import MDACore

@Suite struct UsageBookTests {
    let now = bj("2026-12-12 00:00")

    @Test func distinctVisitsAndSameCardOnly() throws {
        var visits = WidgetVisits()
        func click(_ seconds: Double, id: String? = "only-in-memory") -> [UsageBook.Event] {
            visits.interact(at: now.addingTimeInterval(seconds), currentID: id, currentVisible: false, plan: true, hint: true)
        }
        #expect(click(0) == [.widgetVisit,.currentOutside,.hintAvailable])
        #expect(click(3).isEmpty)
        let wrongCard = visits.becameVisible("other", at: now.addingTimeInterval(5))
        #expect(!wrongCard)
        let returned = visits.becameVisible("only-in-memory", at: now.addingTimeInterval(30))
        #expect(returned)
        let duplicate = visits.becameVisible("only-in-memory", at: now.addingTimeInterval(30))
        #expect(!duplicate)
        #expect(click(60).isEmpty)
        #expect(!click(120).isEmpty)
        let late = visits.becameVisible("only-in-memory", at: now.addingTimeInterval(151))
        #expect(!late)
        #expect(click(180, id: nil) == [.widgetVisit,.hintAvailable])
        #expect(visits.interact(at: now.addingTimeInterval(240),currentID: "a",currentVisible: nil,plan: true,hint: false) == [.widgetVisit,.planAvailable])
    }

    @Test func shortcutRequiresSameCardAndTimelyArrival() {
        var visits = WidgetVisits()
        visits.locate("a", at: now)
        let other = visits.located("b", at: now)
        let success = visits.located("a", at: now.addingTimeInterval(4))
        let duplicate = visits.located("a", at: now.addingTimeInterval(5))
        visits.locate("b", at: now)
        let late = visits.located("b", at: now.addingTimeInterval(6))
        #expect(!other && success && !duplicate && !late)
    }

    @Test func calendarBoundariesRetentionAndFileShape() throws {
        var book = UsageBook()
        for day in [28,27,14,13,7,6,1,0] {
            book.record([.accept,.skip], at: now.addingTimeInterval(-Double(day)*86400))
        }
        book.record([.skip],at: now.addingTimeInterval(-1))
        let encoded = try JSONEncoder().encode(book)
        let stored = try #require(JSONSerialization.jsonObject(with: encoded) as? [String:[String:[String:Int]]])
        #expect(stored.keys.sorted() == ["days"])
        #expect(stored["days"]?.count == 7)
        #expect(stored["days"]?["2026-12-11"] == ["accept":1,"skip":2])
        var read = try JSONDecoder().decode(UsageBook.self,from: encoded)
        #expect(read.week(ending: now).activeDays == 3)
        #expect(read.week(ending: now)[.skip] == 4)
        #expect(read.week(ending: now.addingTimeInterval(-7*86400))[.accept] == 2)
        let trimmed = read.trim(at: now.addingTimeInterval(28*86400))
        #expect(trimmed)
        #expect(read.week(ending: now).activeDays == 0)
    }

    @Test func silenceAndDismissalsAreNotNegativeFeedback() {
        var book = UsageBook()
        for _ in 0..<20 { book.record([.badge,.acknowledge,.currentOutside], at: now) }
        #expect(book.week(ending: now).nextCheck.contains("积累"))
        book.record([.returnedToView,.returnedToView,.returnedToView], at: now)
        #expect(book.week(ending: now).nextCheck.contains("定位"))
        book.record([.interrupt,.interrupt], at: now)
        #expect(book.week(ending: now).nextCheck.contains("打扰"))
    }
}
