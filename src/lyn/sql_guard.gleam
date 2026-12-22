//// Studio's SQL Runner: is a statement a single read? One that isn't runs only when the
//// developer ticks "Allow write queries". A read then runs with `PRAGMA query_only`
//// (`db.read`), so that SQLite itself refuses a write that got past these rules. The
//// same rules as in every Lyn port.

import gleam/bool
import gleam/list
import gleam/result
import gleam/string
import lyn/ffi

const starts = [
  "SELECT", "WITH", "VALUES", "EXPLAIN", "SHOW", "DESCRIBE", "DESC",
]

const words = [
  "INSERT", "UPDATE", "DELETE", "MERGE", "UPSERT", "CREATE", "DROP", "ALTER",
  "TRUNCATE", "RENAME", "ATTACH", "DETACH", "VACUUM", "REINDEX", "ANALYZE",
  "ANALYSE", "GRANT", "REVOKE", "INTO", "COPY", "CALL", "EXEC", "EXECUTE", "DO",
  "LOCK", "UNLOCK", "SET", "RESET", "LOAD", "HANDLER", "PREPARE", "DEALLOCATE",
  "LISTEN", "NOTIFY", "CHECKPOINT", "CLUSTER", "BEGIN", "COMMIT", "ROLLBACK",
  "SAVEPOINT", "RELEASE", "OUTFILE", "DUMPFILE", "UESCAPE", "SHUTDOWN", "KILL",
  "DBCC", "BACKUP", "RESTORE", "DENY", "RECONFIGURE", "WAITFOR", "WRITETEXT",
  "UPDATETEXT", "BULK",
]

/// Functions that do more than read the database.
const functions =
  "\\A(?:LOAD_EXTENSION|LOAD_FILE|READFILE|WRITEFILE|EDIT|FTS3_TOKENIZER|LO_.*|LOWRITE|LOREAD|NEXTVAL|SETVAL|LASTVAL|SET_CONFIG|SLEEP|BENCHMARK|XP_.*|SP_.*|OPENROWSET|OPENQUERY|OPENDATASOURCE|DBLINK.*|QUERY_TO_XML.*|CURSOR_TO_XML.*|TABLE_TO_XML.*|SCHEMA_TO_XML.*|DATABASE_TO_XML.*|GET_LOCK|RELEASE_LOCK|RELEASE_ALL_LOCKS|MASTER_.*_WAIT|SOURCE_POS_WAIT|SYS_EXEC|SYS_EVAL|PG_(?:READ_|LS_|FILE_|SLEEP|ADVISORY_|TRY_ADVISORY_|LOGICAL_|REPLICATION_|CREATE_|DROP_|COPY_|BACKUP_|START_BACKUP|STOP_BACKUP|STAT_RESET|STAT_FILE|WAL_REPLAY_|LOG_|TERMINATE_|CANCEL_|RELOAD_CONF|ROTATE_LOGFILE|SWITCH_WAL|PROMOTE|NOTIFY|EXPORT_SNAPSHOT).*)\\z"

const pragmas_of_a_table = [
  "table_info", "table_xinfo", "index_list", "index_info", "index_xinfo",
  "foreign_key_list", "foreign_key_check", "integrity_check", "quick_check",
]

const pragmas = [
  "database_list", "collation_list", "compile_options", "function_list",
  "module_list", "pragma_list", "table_list", "user_version", "schema_version",
  "application_id", "page_count", "page_size", "freelist_count", "encoding",
  "journal_mode", "foreign_keys", "data_version", "auto_vacuum", "cache_size",
  "synchronous", "busy_timeout", "query_only",
]

type Token {
  Word(String)
  /// A name in quotes, with them.
  Name(String)
  Text
  Mark(String)
}

/// Ok for a single statement that only reads; else why not, in words ("UPDATE is not for
/// reading").
pub fn check(sql: String) -> Result(Nil, String) {
  use tokens <- result.try(tokens(sql))
  let tokens =
    tokens
    |> list.reverse
    |> list.drop_while(fn(t) { t == Mark(";") })
    |> list.reverse
  use <- bool.guard(
    list.contains(tokens, Mark(";")),
    Error("only one statement at a time"),
  )
  case tokens {
    [Word(first), ..rest] -> {
      let first = string.uppercase(first)
      case first, list.contains(starts, first) {
        "PRAGMA", _ -> check_pragma(rest)
        _, True -> check_words(rest, first)
        _, False -> not_a_read()
      }
    }
    _ -> not_a_read()
  }
}

fn not_a_read() -> Result(Nil, String) {
  Error(
    "a read starts with SELECT, WITH, VALUES, EXPLAIN, SHOW, DESCRIBE or PRAGMA",
  )
}

fn check_words(tokens: List(Token), first: String) -> Result(Nil, String) {
  case tokens {
    [] -> Ok(Nil)
    [token, ..rest] -> {
      let #(name, denied) = case token {
        Word(w) -> {
          let upper = string.uppercase(w)
          #(upper, case first != "SHOW" || upper == "INTO" {
            True -> denied_word(upper)
            False -> Error(Nil)
          })
        }
        Name(n) -> #(
          string.uppercase(
            string.trim(string.slice(n, 1, string.length(n) - 2)),
          ),
          Error(Nil),
        )
        _ -> #("", Error(Nil))
      }
      let called = case rest {
        [Mark("("), ..] -> ffi.regex_match(name, functions)
        _ -> False
      }
      case denied, called {
        Ok(word), _ -> Error(word <> " is not for reading")
        _, True -> Error(name <> "() does more than read the database")
        _, False -> check_words(rest, first)
      }
    }
  }
}

/// Some servers read 1.0INTO as 1.0 INTO: a word that starts with digits is checked from
/// each of its positions.
fn denied_word(upper: String) -> Result(String, Nil) {
  case
    list.contains(words, upper),
    ffi.regex_match(upper, "\\A[0-9]"),
    string.pop_grapheme(upper)
  {
    True, _, _ -> Ok(upper)
    False, True, Ok(#(_, rest)) -> denied_inside(rest)
    _, _, _ -> Error(Nil)
  }
}

fn denied_inside(upper: String) -> Result(String, Nil) {
  case list.contains(words, upper), string.pop_grapheme(upper) {
    True, _ -> Ok(upper)
    False, Ok(#(_, rest)) -> denied_inside(rest)
    False, Error(_) -> Error(Nil)
  }
}

fn check_pragma(tokens: List(Token)) -> Result(Nil, String) {
  // (main.table_info)
  let tokens = case tokens {
    [_, Mark("."), ..rest] -> rest
    _ -> tokens
  }
  let #(name, rest) = case tokens {
    [Word(w), ..rest] -> #(string.lowercase(w), rest)
    _ -> #("", [])
  }
  let of_a_table = list.contains(pragmas_of_a_table, name)
  use <- bool.guard(
    !of_a_table && !list.contains(pragmas, name),
    Error("PRAGMA " <> name <> " is not one of those that only read"),
  )
  case rest {
    [] -> Ok(Nil)
    [Mark("("), Word(_), Mark(")")]
      | [Mark("("), Name(_), Mark(")")]
      | [Mark("("), Text, Mark(")")]
      if of_a_table
    -> Ok(Nil)
    _ -> Error("PRAGMA " <> name <> " would set a value")
  }
}

/// Blanks, comments, texts, quoted names, words, and any other character alone.
const pattern =
  "(?s)([ \\t\\n\\r\\f\\x0b]++|--[^\\n]*+|/\\*(?:(?!\\*/).)*+\\*/|'(?:[^']++|'')*+'|\"(?:[^\"]++|\"\")*+\"|`(?:[^`]++|``)*+`|\\[[^\\]]*+\\]|(?:\\w|[^\\x00-\\x7f])(?:[\\w$]|[^\\x00-\\x7f])*+|.)"

fn tokens(sql: String) -> Result(List(Token), String) {
  use <- bool.guard(
    string.contains(sql, "\u{0000}"),
    Error("it contains a NUL byte"),
  )
  let parts = list.flatten(ffi.regex_find_all(sql, pattern))
  // (a pattern that gave up says nothing about the rest)
  use <- bool.guard(string.concat(parts) != sql, Error("it can't be read"))
  read_tokens(parts, [])
}

fn read_tokens(
  parts: List(String),
  acc: List(Token),
) -> Result(List(Token), String) {
  case parts {
    [] -> Ok(list.reverse(acc))
    ["/", "*", ..] -> bad_comment()
    ["'", ..] | ["\"", ..] | ["`", ..] | ["[", ..] ->
      Error("a quote is not closed")
    [part, ..rest] -> {
      let starts = string.starts_with(part, _)
      let is = ffi.regex_match(part, _)
      use <- bool.lazy_guard(starts("--"), fn() {
        // some servers end a comment there, others go on
        case is("\\r(?!\\z)") {
          True -> Error("a comment contains a carriage return")
          False -> read_tokens(rest, acc)
        }
      })
      use <- bool.lazy_guard(starts("/*"), fn() {
        case is("\\A/\\*(?:!|\\+|M!)|.(?s:.)*/\\*") {
          True -> bad_comment()
          False -> read_tokens(rest, acc)
        }
      })
      let token = case
        starts("'"),
        starts("\"") || starts("`") || starts("["),
        is("\\A(?:\\w|[^\\x00-\\x7f])")
      {
        True, _, _ -> Text
        _, True, _ -> Name(part)
        _, _, True -> Word(part)
        _, _, False -> Mark(part)
      }
      use <- bool.guard(
        token == Word(part) && is("[\\p{Z}\\x{85}]"),
        Error("it has a space outside quotes that is not an ordinary one"),
      )
      case is("\\A[ \\t\\n\\r\\f\\x0b]") {
        True -> read_tokens(rest, acc)
        False -> read_tokens(rest, [token, ..acc])
      }
    }
  }
}

fn bad_comment() -> Result(a, String) {
  Error("a comment is nested, not closed, or one that the server runs (/*! */)")
}
