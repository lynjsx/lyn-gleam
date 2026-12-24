//// Which columns the placeholders of a statement belong to: what the profiler goes by when
//// it hides values. The cases are lyn-php's (tests/ProfilerTest.php), as far as SQLite has
//// them.

import gleam/bit_array
import gleam/dict
import gleam/int
import gleam/list
import gleam/string
import gleeunit/should
import lyn/ffi
import lyn/json.{JInt, JStr}
import lyn/mask
import lyn/redact

/// A statement, the number of its values, and the columns of each of its placeholders: `+` between those of one, `?`
/// for one that the statement doesn't tell.
const cases = [
  #("INSERT INTO t (a, secret, b) VALUES (1, ?, ?)", 2, "secret b"),
  #(
    "INSERT INTO t (a, secret, b) VALUES ('x, (?', ?, NULL), (?, 'it''s', ?)",
    3,
    "secret a b",
  ),
  #(
    "INSERT INTO t (a, secret, b) VALUES (COALESCE(?, 1, 2), LOWER(?), ?)",
    3,
    "a secret b",
  ),
  #(
    "INSERT INTO t (a, b, secret) VALUES (?, -1.5e3, ?),(?,?,?)",
    5,
    "a secret a b secret",
  ),
  #("INSERT INTO t (a, secret) VALUES (/* , ? */ 1, -- , ?\n ?)", 1, "secret"),
  #(
    "INSERT INTO t (a, tags, secret) VALUES (1, ARRAY[?, ?], ?)",
    3,
    "tags tags secret",
  ),
  #(
    "INSERT INTO t (a, secret) VALUES (CASE WHEN ? THEN 1 ELSE 2 END, ?)",
    2,
    "a secret",
  ),
  #(
    "INSERT INTO t (a, owner) VALUES (?, (SELECT id FROM u WHERE token = ?))",
    2,
    "a owner+token",
  ),
  #(
    "INSERT INTO \"my db\".\"my (t)\" (\"a, b\", \"secret\"\" (x)\") VALUES (1, ?)",
    1,
    "secret\" (x)",
  ),
  #(
    "INSERT INTO `s`.`t` (`a`, `VALUES`, `secret`) VALUES (1, 2, ?)",
    1,
    "secret",
  ),
  #(
    "INSERT INTO [dbo].[my t] ([a], [secret (x)]) OUTPUT inserted.id VALUES (1, ?)",
    1,
    "secret (x)",
  ),
  #("insert\n into\tt(a,secret)values(1,?)", 1, "secret"),
  #("INSERT INTO t (\"ключ\", пароль) VALUES (1, ?)", 1, "пароль"),
  #("INSERT OR REPLACE INTO t (a, secret) VALUES (1, ?)", 1, "secret"),
  #("INSERT IGNORE INTO t (a, secret) VALUE (1, ?)", 1, "secret"),
  #("REPLACE INTO t (a, secret) VALUES (1, ?)", 1, "secret"),
  #(
    "INSERT INTO t AS x (a, secret) OVERRIDING SYSTEM VALUE VALUES (1, ?)",
    1,
    "secret",
  ),
  #(
    "INSERT INTO t (a, secret) VALUES (1, ?) ON CONFLICT (a) DO UPDATE SET b = ?, secret = excluded.secret, c = ? RETURNING id",
    3,
    "secret b c",
  ),
  #(
    "INSERT INTO t (a, secret) VALUES (1, ?) ON DUPLICATE KEY UPDATE a = VALUES(a), secret = ?, b = ?",
    3,
    "secret secret b",
  ),
  #("INSERT INTO t SET a = ?, secret = ?", 2, "a secret"),
  #(
    "INSERT INTO t (a, secret, b) SELECT 1, ?, ? FROM u WHERE id = ? UNION ALL SELECT ?, ?, 3",
    5,
    "secret b id a secret",
  ),
  #(
    "INSERT INTO t (a, secret) (SELECT 1, ? FROM u WHERE id = ?)",
    2,
    "secret id",
  ),
  #(
    "WITH u AS (SELECT id FROM v WHERE n = ?) INSERT INTO t (a, secret) SELECT id, ? FROM u",
    2,
    "n secret",
  ),
  #(
    "INSERT INTO t (a, secret) WITH u AS (SELECT 1 WHERE n = ?) SELECT 1, ? FROM u",
    2,
    "n secret",
  ),
  #("INSERT INTO a (x, y) VALUES (?, ?); UPDATE b SET z = ?", 3, "x y z"),
  #("INSERT INTO t DEFAULT VALUES", 0, ""),
  #("INSERT INTO t VALUES (1, ?, ?)", 2, "? ?"),
  #("INSERT INTO t SELECT ?, ? FROM u WHERE id = ?", 3, "? ? id"),
  #("INSERT INTO t (a) VALUES (?, ?)", 2, "a ?"),
  #("INSERT INTO t", 0, ""),
  #("INSERT", 0, ""),
  #(
    "MERGE INTO t USING (SELECT ? AS [a], ? AS [secret]) AS [s] ON (t.a = s.a) WHEN NOT MATCHED THEN INSERT ([a], [secret]) VALUES ([s].[a], ?);",
    3,
    "a secret secret",
  ),
  #(
    "MERGE INTO t USING (VALUES (1, ?, ?), (?, ?, ?)) AS s (a, secret, b) ON t.a = s.a",
    5,
    "secret b a secret b",
  ),
  #("SELECT * FROM (VALUES (?, ?)) v", 2, "? ?"),
  #(
    "SELECT * FROM (VALUES ROW(?, 1), ROW(2, ?)) AS v (a, secret)",
    2,
    "?+a ?+secret",
  ),
  #(
    "SELECT * FROM t WHERE a = 1 AND \"t\".\"secret\" = ? OR b <> ? LIMIT ? OFFSET ?",
    4,
    "secret b  ",
  ),
  #(
    "SELECT * FROM t WHERE secret IN (?, ?) AND b NOT IN (?) AND c NOT LIKE ? AND ? < d",
    5,
    "secret secret b c d",
  ),
  #(
    "SELECT * FROM t WHERE secret BETWEEN ? AND ? AND ? = b",
    3,
    "secret secret b",
  ),
  #(
    "UPDATE t SET a = a + ?, secret = COALESCE(?, secret), b = CASE WHEN c = ? THEN ? ELSE b END WHERE LOWER(d) = ?",
    5,
    "a secret b+c b d",
  ),
  #(
    "UPDATE t SET a = REPLACE(a, ?, ?), b = INSERT(b, 1, 2, ?), secret = ?",
    4,
    "a a b secret",
  ),
  #("SELECT * FROM t WHERE LOWER(?) = secret", 1, "secret"),
  #("SELECT * FROM t WHERE CAST(? AS TEXT) = secret", 1, "TEXT+secret"),
  #(
    "SELECT * FROM t WHERE (secret, a) = (?, ?) AND b = ?",
    3,
    "a+secret a+secret b",
  ),
  #(
    "SELECT * FROM t WHERE (a, secret) IN ((?, ?), (?, ?))",
    4,
    "a+secret a+secret a+secret a+secret",
  ),
  #("UPDATE t SET (secret, a) = ROW(?, ?), b = ?", 3, "a+secret a+secret b"),
  #(
    "SELECT * FROM t WHERE COALESCE(secret, '') = ? AND ? = COALESCE(b, secret, 'x')",
    2,
    "secret b+secret",
  ),
  #("SELECT * FROM t WHERE ? = LOWER(t.secret) OR ? = b", 2, "secret b"),
  #(
    "SELECT * FROM t WHERE secret || a = ? AND ? IN (b, secret)",
    2,
    "a+secret b+secret",
  ),
  #(
    "SELECT * FROM t WHERE (a = ? OR secret = ?) AND NOT (secret = 1 AND a = 2) AND b = ?",
    3,
    "a secret b",
  ),
  #(
    "SELECT * FROM t WHERE secret IS NOT DISTINCT FROM ? AND SUBSTRING(secret FROM ? FOR 2) = b",
    2,
    "secret b+secret",
  ),
  #(
    "SELECT ARRAY[?], b FROM t WHERE secret && ARRAY[?] AND ARRAY[?, 1] = a AND secret = ANY(ARRAY[?])",
    4,
    " secret a secret",
  ),
  #("UPDATE t SET a = ARRAY[?], secret = ARRAY[b, ?]", 2, "a b+secret"),
  #(
    "SELECT * FROM t WHERE CASE secret WHEN ? THEN 1 WHEN ? THEN ? ELSE ? END = b",
    4,
    "b+secret b+secret b b",
  ),
  #(
    "SELECT * FROM t WHERE CASE ? WHEN 1 THEN 2 WHEN secret THEN a END = b",
    1,
    "b+secret",
  ),
  #(
    "SELECT CASE WHEN secret = ? AND c = ? THEN b WHEN c = ? THEN ? END, CASE a WHEN 1 THEN 2 WHEN ? END FROM t",
    5,
    "secret c c  a",
  ),
  #(
    "SELECT 1 WHERE c1 || c2 || c3 || c4 || c5 || c6 || c7 || c8 || c9 || c10 || c11 || c12 || c13 || c14 || c15 || c16 || c17 || c18 || c19 || c20 || c21 || c22 || c23 || c24 || c25 || c26 || c27 || c28 || c29 || c30 || c31 || c32 || c33 || c34 || c35 || c36 || c37 || c38 || c39 || c40 || c41 || c42 || c43 || c44 || c45 || c46 || c47 || c48 || c49 || c50 || c51 || c52 || c53 || c54 || c55 || c56 || c57 || c58 || c59 || c60 = ?",
    1,
    "?+c1+c10+c11+c12+c13+c14+c15+c16+c17+c18+c19+c2+c20+c21+c22+c23+c24+c25+c26+c27+c28+c29+c3+c30+c31+c32+c33+c34+c35+c36+c37+c38+c39+c4+c40+c41+c42+c43+c44+c45+c46+c47+c48+c49+c5+c50+c6+c7+c8+c9",
  ),
  #(
    "INSERT INTO t (a, secret) SELECT ?, ? UNION SELECT ?, ? INTERSECT SELECT ?, ?",
    6,
    "a secret a secret a secret",
  ),
  #(
    "INSERT INTO t (a, secret) (SELECT ?, ?) UNION ALL ((SELECT ?, ?)) ORDER BY 1 LIMIT ?",
    5,
    "a secret a secret ",
  ),
  #("INSERT INTO t (a, secret) SELECT u.*, ? FROM u", 1, "?"),
  #(
    "INSERT INTO t (a, secret) SELECT 1, 2 * ? FROM u ON CONFLICT (a) DO UPDATE SET b = ?",
    2,
    "secret b",
  ),
  #("INSERT INTO t (a, secret) (VALUES (?, ?))", 2, "a secret"),
  #(
    "INSERT INTO t (a, secret) WITH u AS (SELECT ? AS x, ? AS y WHERE n = ?), v AS (SELECT 1) SELECT x, ? FROM u",
    4,
    "?+x ?+y n secret",
  ),
  #(
    "INSERT INTO t (a, secret) WITH u (x, secret) AS (VALUES (?, 1)) VALUES (?, ?)",
    3,
    "?+secret+x a secret",
  ),
  #(
    "UPDATE t SET secret = v.x FROM (SELECT ? AS x FROM w WHERE n = ?) v WHERE t.id = ?",
    3,
    "?+x n id",
  ),
  #(
    "SELECT COUNT(*) FROM (SELECT * FROM t WHERE a = ? AND secret = ?) AS s JOIN unnest(?) AS token ON b = ?",
    4,
    "a secret ?+token b",
  ),
  #(
    "WITH secrets AS (INSERT INTO t (a, secret) VALUES (?, ?) RETURNING id), d AS (UPDATE t SET a = ?, secret = ? WHERE b = ?) SELECT 1",
    5,
    "a secret a secret b",
  ),
  #(
    "MERGE INTO t USING (SELECT 1 AS b, ?) AS s ON (t.a = s.a) WHEN MATCHED THEN UPDATE SET c = ?",
    2,
    "? c",
  ),
  #(
    "SELECT * FROM t WHERE (SELECT * FROM u) = ? AND (SELECT u.* FROM u) = ?",
    2,
    "? ?",
  ),
  #("INSERT INTO t (a, secret) VALUES (?2, ?1)", 2, "secret a"),
  #("INSERT INTO t (a, secret, b) VALUES (?2, ?, 1)", 3, "? a secret"),
  #(
    "INSERT INTO t (a, secret) VALUES (:a, @b), ($c, :a)",
    3,
    "a+secret b+secret a+c",
  ),
  #("SELECT ?", 1, ""),
  // the key of a secret in JSON, and a function that says what it takes
  #(
    "SELECT * FROM t WHERE data->>'secret' = ? AND data->>'a' = ? AND b = 'secret'",
    2,
    "data+secret data",
  ),
  #(
    "UPDATE t SET data = json_set(data, '$.secret', ?), b = ? WHERE kind = 'secret' AND c = ?",
    3,
    "$.secret+data b c",
  ),
  #("SELECT set_secret(?, ?), LOWER(?)", 3, "set_secret set_secret "),
  #(
    "SELECT 'secretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecret' || ?",
    1,
    "",
  ),
  // another name for a column
  #(
    "WITH u AS (SELECT LOWER(secret) AS s, b AS c FROM t AS b) SELECT * FROM u WHERE s = ? AND C = ?",
    2,
    "s+secret C+b",
  ),
  #(
    "SELECT x AS y, CAST(b AS y) FROM (SELECT secret AS X FROM t) AS u WHERE y = ? AND b = ?",
    2,
    "secret+x+y b",
  ),
  // a query of all columns: which one it gives isn't said
  #("SELECT 1 FROM t WHERE (SELECT * FROM u) = ? AND a = ?", 2, "? a"),
  #(
    "SELECT 1 FROM t WHERE ? IN (SELECT u.* FROM u) AND ? = (SELECT COUNT(*) FROM u)",
    2,
    "? ",
  ),
  #(
    "SELECT 1 FROM t WHERE ? IN (SELECT a, * FROM u) OR ? IN (SELECT DISTINCT * FROM u) OR ? IN (TABLE u) OR 2 * ? = b",
    4,
    "?+a ? ?+TABLE+u b",
  ),
  // SQLite's numbers
  #(
    "INSERT INTO t (a, secret, b, c) VALUES (?3, ?1, ?, ?1)",
    4,
    "c+secret ? a b",
  ),
  #("SELECT 1 WHERE a = ?3", 3, "? ? a"),
  // what a function makes rows of
  #(
    "UPDATE t SET secret = u.s FROM unnest(?, ?) AS u (id, s) WHERE t.id = u.id AND b = ?",
    3,
    "?+id+s ?+id+s b",
  ),
  #("SELECT * FROM login(?, LOWER(?)) WHERE a = ?", 3, "? ? a"),
]

fn read(sql: String, given: Int) -> String {
  case redact.columns(sql, given) {
    Error(_) -> "-"
    Ok(columns) ->
      dict.to_list(columns)
      |> list.sort(fn(a, b) { int.compare(a.0, b.0) })
      |> list.map(fn(c) { string.join(list.sort(c.1, string.compare), "+") })
      |> string.join(" ")
  }
}

pub fn the_columns_of_placeholders_test() {
  use c <- list.each(cases)
  #(c.0, read(c.0, c.1)) |> should.equal(#(c.0, c.2))
}

pub fn what_can_not_be_read_test() {
  // another number of values than placeholders, a text or a name without an end, a
  // placeholder where none can be
  read("SELECT 1 WHERE a = ?", 3) |> should.equal("-")
  read("SELECT 1 WHERE a = 'it AND b = ?", 1) |> should.equal("-")
  read("SELECT 1 WHERE \"a = ?", 1) |> should.equal("-")
  read("INSERT INTO t (a) ? SELECT ?", 2) |> should.equal("-")
  read("SELECT ?1234567890", 1) |> should.equal("-")
  read("SELECT ?999999", 999_999) |> should.equal("-")
  // words and brackets where they can't be: the statement is wrong, or was misread
  [
    #("SELECT CASE a ? THEN 1 SELECT ? ; ELSE 3 END", 2),
    #("CASE 0 ? ELSE UPDATE THEN USING (THEN", 1),
    #("SELECT CASE a WHEN 1 THEN ? SELECT ? END", 2),
    #("SELECT CASE a WHEN ? THEN 1 FROM t", 1),
    #("CASE [ ? ] THEN INSERT INSERT t (a) THEN", 1),
    #("SELECT 1 WHERE a = ?) OR b = ?", 2),
    #("SELECT 1 WHERE a = (? ; b = ?", 2),
    #("INSERT INTO t (a, b) VALUES (?, ?", 2),
    #("INSERT INTO t (a, b) VALUES (? ; ?)", 2),
    #("SELECT (CASE WHEN a = ?) FROM t", 1),
    #(")) ] END , ? (", 1),
    #("UPDATE t SET `b = 1, a = ?", 1),
  ]
  |> list.each(fn(c) { #(c.0, read(c.0, c.1)) |> should.equal(#(c.0, "-")) })
  read(string.repeat("(", 600) <> "?", 1) |> should.equal("-")
  read("SELECT ? -- " <> string.repeat("x", 200_000), 1) |> should.equal("-")
  redact.bindings("INSERT INTO t (a) VALUES (?", [JStr("x"), JInt(7)], [])
  |> json.encode
  |> should.equal("[\"" <> mask.dots <> "\",7]")
}

/// Statements that are built to be slow: a request waits for its profile.
pub fn any_statement_is_read_in_under_a_second_test() {
  let fill = fn(start: String, part: String) {
    start
    <> string.repeat(
      part,
      190_000 / bit_array.byte_size(bit_array.from_string(part)),
    )
  }
  [
    fill("", "("),
    fill("", "CASE "),
    fill("", "[x"),
    fill("", "? "),
    fill("", "? a "),
    fill("", ":a"),
    fill("", "INSERT("),
    fill("", "INSERT(a "),
    fill("", "REPLACE(a,"),
    fill("", "[a?]"),
    fill("", "INSERT INTO t OUTPUT a "),
    fill("", "(?)"),
    fill("", "a=?1 OR "),
    fill("", "VALUES (?),"),
    fill("", "(VALUES (?)) AS s (a) "),
    fill("", "CASE a WHEN ? END "),
    fill("SELECT * FROM t WHERE ", "x AS x1, ? "),
    fill("SELECT ", "a AS b, b AS a, ") <> "1 WHERE a = ?",
    fill("SELECT ", "f(token) AS t, ") <> "1 WHERE t = ?",
    fill("INSERT INTO t (a, b) SELECT 1, 2 ", "UNION SELECT ?, ? "),
    fill(string.repeat("a = (", 490), "?,"),
    fill("'", "''"),
    fill(string.repeat("? ", 40_000), "b"),
    string.repeat("x", 5_000_000),
  ]
  |> list.each(fn(sql) {
    let start = ffi.now_ms()
    let _ = redact.columns(sql, list.length(string.split(sql, "?")) - 1)
    let took = ffi.now_ms() - start
    case took < 2000 {
      True -> Nil
      False ->
        panic as {
          string.slice(sql, 0, 40) <> " took " <> int.to_string(took) <> " ms"
        }
    }
  })
}

pub fn a_long_statement_is_cut_after_its_secrets_test() {
  let note = "… (cut at 100,000 characters)"
  let x = string.repeat("x", _)
  let secret = "s3cret-word"
  [
    #("é" <> x(99_999), "é" <> x(99_999)),
    #("é" <> x(100_000), "é" <> x(99_999) <> note),
    #(string.repeat("😀", 300_000), string.repeat("😀", 100_000) <> note),
    #(
      x(99_990) <> secret <> "yz" <> x(600_000),
      x(99_990) <> mask.dots <> "yz" <> note,
    ),
  ]
  // (not should.equal: it would print them)
  |> list.each(fn(c) {
    { redact.statement(c.0, [secret]) == c.1 } |> should.be_true
  })
}
