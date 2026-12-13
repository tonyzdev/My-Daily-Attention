import Foundation
import GRDB

/// A bare deferral is a local instruction, not permission to book the first
/// free slot. Match the entire phrase so "下午三点以后" stays a scheduling hint.
public enum TodoTiming {
  public static func deferred(_ text: String?) -> Bool {
    guard let text else { return false }
    let phrase = text.lowercased().filter { !$0.isWhitespace && !$0.isPunctuation }
    return phrase.wholeMatch(
      of:
        /(?:暂时)?(?:先)?(?:暂缓|暂不安排|不安排|不排|别排|不排了|不着急|不急|有空再说|回头再说|改天再说|再说|(?:以后|之后|改天|回头|等有空|有空|等以后|等之后|晚点|稍后)(?:有空|有时间)?(?:再说|再看|再做|再安排|再排|的时候)?|later|someday|notnow)(?:吧|了)?/
    ) != nil
  }

  static func deferredIDs(_ db: Database) throws -> Set<String> {
    let items = try Row.fetchAll(
      db,
      sql: """
        SELECT id,when_hint FROM next_steps WHERE hint_by='user' AND when_hint IS NOT NULL
        AND done_at IS NULL AND dropped_at IS NULL
        """)
    return Set(items.compactMap { deferred($0["when_hint"]) ? $0["id"] as String : nil })
  }

  static func hasNewHint(_ db: Database, since: Double, userOnly: Bool) throws -> Bool {
    let rows = try Row.fetchAll(
      db,
      sql: """
        SELECT when_hint,hint_by FROM next_steps WHERE done_at IS NULL AND dropped_at IS NULL
        AND hint_at > ? AND ((?=1 AND hint_by='user') OR (?=0 AND when_hint IS NOT NULL))
        """, arguments: [since, userOnly, userOnly])
    return rows.contains { ($0["hint_by"] as String?) != "user" || !deferred($0["when_hint"]) }
  }
}
