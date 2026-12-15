import Foundation
import GRDB

/// Only explicit grouping writes links. Distinct projects never share a matter
/// implicitly, even when folded into the same parent.
public enum ProjectMatter {
  public static func links(_ db: Database) throws -> [String: [String: String]] {
    var result = [String: [String: String]]()
    for row in try Row.fetchAll(db, sql: "SELECT line,evidence,matter FROM project_matter_links") {
      result[row["line"], default: [:]][row["evidence"]] = row["matter"] as String
    }
    return result
  }
  public static func join(_ db: Database, _ a: ProjectProgress, _ b: ProjectProgress) throws {
    guard a.line == b.line, a.id != b.id else {
      throw SphereStore.Failure.invalidState("不同项目不可合并事项")
    }
    let previous = try links(db)[a.line] ?? [:]
    let id = previous[a.id] ?? previous[b.id] ?? IDs.new()
    if let other = previous[b.id], other != id {
      try db.execute(
        sql: "UPDATE project_matter_links SET matter=? WHERE line=? AND matter=?",
        arguments: [id, a.line, other])
    }
    for item in [a, b] {
      try db.execute(
        sql: "INSERT OR REPLACE INTO project_matter_links(line,evidence,matter) VALUES (?,?,?)",
        arguments: [item.line, item.id, id])
    }
  }
  public static func separate(_ db: Database, _ item: ProjectProgress) throws {
    try db.execute(
      sql: "DELETE FROM project_matter_links WHERE line=? AND evidence=?",
      arguments: [item.line, item.id])
  }
}
