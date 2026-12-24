import Foundation
import JavaScriptCore
import SQLite3

/// The SQLite database an agent keeps its conversations in. Only its agent's
/// JavaScript uses it, on the main thread.
final class AgentDatabase {
  struct Failure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
  }

  private var connection: OpaquePointer?

  init(url: URL) throws {
    let status = sqlite3_open_v2(url.path, &connection, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE, nil)

    guard status == SQLITE_OK else {
      let failure = failure
      close()
      throw failure
    }

    sqlite3_busy_timeout(connection, 5000)
    // The settings chord, Pi's storage library, uses on Node.
    _ = try rows("PRAGMA journal_mode = WAL")
    _ = try rows("PRAGMA synchronous = NORMAL")
  }

  /// Runs one statement and returns its rows, by column name.
  func rows(_ sql: String, _ parameters: [Any] = []) throws -> [[String: Any]] {
    guard connection != nil else {
      throw Failure(message: "The database is closed")
    }

    var statement: OpaquePointer?
    var rest = ""
    let status = sql.withCString { text in
      var tail: UnsafePointer<CChar>?
      let status = sqlite3_prepare_v2(connection, text, -1, &statement, &tail)
      rest = tail.map { String(cString: $0) } ?? ""
      return status
    }
    defer { sqlite3_finalize(statement) }

    guard status == SQLITE_OK else {
      throw failure
    }

    guard let statement, rest.allSatisfy(\.isWhitespace) else {
      throw Failure(message: "Expected one SQL statement")
    }

    guard sqlite3_bind_parameter_count(statement) == parameters.count else {
      throw Failure(message: "The statement and its parameters do not match")
    }

    for (index, value) in parameters.enumerated() {
      guard bind(value, to: Int32(index + 1), of: statement) == SQLITE_OK else {
        throw failure
      }
    }

    var rows: [[String: Any]] = []

    while true {
      switch sqlite3_step(statement) {
      case SQLITE_ROW:
        rows.append(try row(of: statement))
      case SQLITE_DONE:
        return rows
      default:
        throw failure
      }
    }
  }

  func close() {
    sqlite3_close_v2(connection)
    connection = nil
  }

  private var failure: Failure {
    Failure(message: sqlite3_errmsg(connection).map { String(cString: $0) } ?? "SQLite is unavailable")
  }

  /// Takes what JavaScript passes: null, a string, a number or a boolean.
  private func bind(_ value: Any, to index: Int32, of statement: OpaquePointer) -> Int32 {
    switch value {
    case let text as String:
      let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
      return sqlite3_bind_text(statement, index, text, Int32(text.utf8.count), copy)
    case let number as NSNumber:
      // Whole numbers bind as INTEGER, so STRICT columns and LIMIT take them.
      if let integer = Int64(exactly: number.doubleValue) {
        return sqlite3_bind_int64(statement, index, integer)
      }
      return sqlite3_bind_double(statement, index, number.doubleValue)
    default:
      return sqlite3_bind_null(statement, index)
    }
  }

  private func row(of statement: OpaquePointer) throws -> [String: Any] {
    var row: [String: Any] = [:]

    for index in 0 ..< sqlite3_column_count(statement) {
      let name = String(cString: sqlite3_column_name(statement, index))

      switch sqlite3_column_type(statement, index) {
      case SQLITE_INTEGER:
        row[name] = NSNumber(value: sqlite3_column_int64(statement, index))
      case SQLITE_FLOAT:
        row[name] = sqlite3_column_double(statement, index)
      case SQLITE_TEXT:
        let text = sqlite3_column_text(statement, index)
        let count = Int(sqlite3_column_bytes(statement, index))
        row[name] = String(decoding: UnsafeBufferPointer(start: text, count: count), as: UTF8.self)
      case SQLITE_NULL:
        row[name] = NSNull()
      default:
        throw Failure(message: "The database has a blob in \(name)")
      }
    }

    return row
  }
}
