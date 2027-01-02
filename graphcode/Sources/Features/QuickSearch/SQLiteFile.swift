import Foundation
import SQLite3

struct SQLiteFailure: Error, Equatable {
  let code: Int32

  var isFull: Bool { code & 0xff == SQLITE_FULL }

  /// Another has it open just now. Nothing is wrong with the file.
  var isBusy: Bool { code & 0xff == SQLITE_BUSY || code & 0xff == SQLITE_LOCKED }
}

/// The little of SQLite that is needed here. Not for use from two threads at once.
final class SQLiteFile {
  enum Value: Equatable {
    case null
    case int(Int)
    case double(Double)
    case text(String)
    case blob(Data)
  }

  private var handle: OpaquePointer?
  private var statements: [String: OpaquePointer] = [:]
  private static let copied = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

  init(_ file: URL, readOnly: Bool) throws {
    let flags = (readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE) | SQLITE_OPEN_NOMUTEX
    let code = sqlite3_open_v2(file.path, &handle, flags, nil)
    guard code == SQLITE_OK else {
      sqlite3_close_v2(handle)
      handle = nil
      throw SQLiteFailure(code: code)
    }
    sqlite3_busy_timeout(handle, 2000)
  }

  deinit {
    for statement in statements.values { sqlite3_finalize(statement) }
    sqlite3_close_v2(handle)
  }

  var lastRow: Int { Int(sqlite3_last_insert_rowid(handle)) }
  var changed: Int { Int(sqlite3_changes(handle)) }

  @discardableResult
  func run(_ sql: String, _ values: [Value] = []) throws -> [[Value]] {
    var rows: [[Value]] = []
    try each(sql, values) { rows.append($0) }
    return rows
  }

  func each(_ sql: String, _ values: [Value] = [], _ row: ([Value]) -> Void) throws {
    let statement = try prepared(sql)
    defer {
      sqlite3_reset(statement)
      sqlite3_clear_bindings(statement)
    }
    for (index, value) in values.enumerated() {
      try check(bind(value, at: Int32(index + 1), of: statement))
    }
    while true {
      let code = sqlite3_step(statement)
      if code == SQLITE_DONE { return }
      guard code == SQLITE_ROW else { throw SQLiteFailure(code: code) }
      row((0..<sqlite3_column_count(statement)).map { column($0, of: statement) })
    }
  }

  func transaction<Result>(_ body: () throws -> Result) throws -> Result {
    try run("begin immediate")
    do {
      let result = try body()
      try run("commit")
      return result
    } catch {
      _ = try? run("rollback")
      throw error
    }
  }

  private func prepared(_ sql: String) throws -> OpaquePointer {
    if let statement = statements[sql] { return statement }
    var statement: OpaquePointer?
    try check(sqlite3_prepare_v2(handle, sql, -1, &statement, nil))
    guard let statement else { throw SQLiteFailure(code: SQLITE_MISUSE) }
    statements[sql] = statement
    return statement
  }

  private func check(_ code: Int32) throws {
    guard code == SQLITE_OK else { throw SQLiteFailure(code: code) }
  }

  private func bind(_ value: Value, at place: Int32, of statement: OpaquePointer) -> Int32 {
    switch value {
    case .null: sqlite3_bind_null(statement, place)
    case .int(let int): sqlite3_bind_int64(statement, place, Int64(int))
    case .double(let double): sqlite3_bind_double(statement, place, double)
    case .text(let text):
      sqlite3_bind_text(statement, place, text, Int32(text.utf8.count), Self.copied)
    case .blob(let data):
      data.withUnsafeBytes {
        sqlite3_bind_blob(statement, place, $0.baseAddress, Int32($0.count), Self.copied)
      }
    }
  }

  private func column(_ place: Int32, of statement: OpaquePointer) -> Value {
    let count = Int(sqlite3_column_bytes(statement, place))
    switch sqlite3_column_type(statement, place) {
    case SQLITE_INTEGER: return .int(Int(sqlite3_column_int64(statement, place)))
    case SQLITE_FLOAT: return .double(sqlite3_column_double(statement, place))
    case SQLITE_TEXT:
      guard let text = sqlite3_column_text(statement, place) else { return .null }
      return .text(String(decoding: UnsafeBufferPointer(start: text, count: count), as: UTF8.self))
    case SQLITE_BLOB:
      guard let bytes = sqlite3_column_blob(statement, place) else { return .blob(Data()) }
      return .blob(Data(bytes: bytes, count: count))
    default: return .null
    }
  }
}

extension SQLiteFile.Value {
  var int: Int? { if case .int(let int) = self { int } else { nil } }
  var double: Double? {
    switch self {
    case .double(let double): double
    case .int(let int): Double(int)
    default: nil
    }
  }
  var text: String? { if case .text(let text) = self { text } else { nil } }
  var blob: Data? { if case .blob(let data) = self { data } else { nil } }
}
