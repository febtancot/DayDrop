import Foundation
import SQLite3

/// SQLite's built-in `LOWER()` and `LIKE` only fold ASCII. Both search stores
/// register this function so stored text and the typed query are folded by the
/// same Unicode-aware rules. It is only used in queries, never in the schema,
/// so the database files stay readable without it.
enum SQLiteSearchFolding {
    static let functionName = "daydrop_fold"

    /// Canonical composition matters as well as case: file systems can return
    /// decomposed names while keyboards normally produce composed characters.
    static func fold(_ value: String) -> String {
        value
            .folding(options: .caseInsensitive, locale: nil)
            .precomposedStringWithCanonicalMapping
    }

    static func register(in database: OpaquePointer) -> Bool {
        sqlite3_create_function_v2(
            database,
            functionName,
            1,
            SQLITE_UTF8 | SQLITE_DETERMINISTIC,
            nil,
            { context, _, arguments in
                guard let value = arguments?[0], let text = sqlite3_value_text(value) else {
                    sqlite3_result_null(context)
                    return
                }
                let folded = SQLiteSearchFolding.fold(String(cString: text))
                // SQLITE_TRANSIENT: SQLite copies the buffer before returning.
                sqlite3_result_text(
                    context,
                    folded,
                    -1,
                    unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                )
            },
            nil,
            nil,
            nil
        ) == SQLITE_OK
    }
}
