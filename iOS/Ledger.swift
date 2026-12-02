import Foundation
import SQLite3

// Persist PhotoKit placeholder identifiers before its transaction commits. A retry
// checks whether the asset actually exists, including after a process interruption.
final class Ledger {
  private var db: OpaquePointer?
  private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
  init(at url: URL) throws {
    guard sqlite3_open(url.path, &db) == SQLITE_OK else { throw ImportFailure("无法打开进度记录") }
    try execute("CREATE TABLE IF NOT EXISTS records (k TEXT PRIMARY KEY, val TEXT NOT NULL)")
  }
  deinit { sqlite3_close(db) }
  private func execute(_ sql: String) throws {
    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw ImportFailure("无法写入进度记录") }
  }
  func get(_ key: String) throws -> String? {
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, "SELECT val FROM records WHERE k=?", -1, &stmt, nil) == SQLITE_OK
    else { throw ImportFailure("无法读取进度记录") }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, key, -1, transient)
    switch sqlite3_step(stmt) {
    case SQLITE_ROW: return String(cString: sqlite3_column_text(stmt, 0))
    case SQLITE_DONE: return nil
    default: throw ImportFailure("进度读取失败")
    }
  }
  func set(_ key: String, _ value: String) throws {
    try upsert([(key, value)])
  }

  func setBatch(_ entries: [(String, String)]) throws {
    guard !entries.isEmpty else { return }
    try execute("BEGIN IMMEDIATE")
    do {
      try upsert(entries)
      try execute("COMMIT")
    } catch {
      try? execute("ROLLBACK")
      throw error
    }
  }

  private func upsert(_ entries: [(String, String)]) throws {
    var stmt: OpaquePointer?
    guard
      sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO records VALUES (?,?)", -1, &stmt, nil)
        == SQLITE_OK
    else { throw ImportFailure("无法保存进度") }
    defer { sqlite3_finalize(stmt) }
    for (key, value) in entries {
      guard sqlite3_bind_text(stmt, 1, key, -1, transient) == SQLITE_OK,
        sqlite3_bind_text(stmt, 2, value, -1, transient) == SQLITE_OK,
        sqlite3_step(stmt) == SQLITE_DONE, sqlite3_reset(stmt) == SQLITE_OK
      else { throw ImportFailure("进度记录失败") }
    }
  }
}
