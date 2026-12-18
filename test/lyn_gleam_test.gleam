import gleeunit
import gleeunit/should
import lyn/crypto
import lyn/html
import lyn/json.{JArr, JBool, JInt, JObj, JStr}

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn json_roundtrip_and_html_safe_test() {
  let obj =
    JObj([
      #("name", JStr("Alice <script>&")),
      #("count", JInt(42)),
      #("ok", JBool(True)),
      #("tags", JArr([JStr("a"), JStr("b")])),
    ])
  let encoded = json.encode(obj)
  let assert Ok(parsed) = json.parse(encoded)
  json.get_str(parsed, "name", "")
  |> should.equal("Alice <script>&")
  json.get_int(parsed, "count", 0)
  |> should.equal(42)

  // H-27 HTML-safe JSON encoding escapes <, >, &
  let safe = json.encode_html_safe(obj)
  should.be_false(string_contains(safe, "<script>"))
  should.be_true(string_contains(safe, "\\u003c"))
}

pub fn crypto_password_and_hmac_test() {
  let hash = crypto.hash_password("super-secret-pass")
  should.be_true(crypto.verify_password("super-secret-pass", hash))
  should.be_false(crypto.verify_password("wrong-pass", hash))
  should.be_true(crypto.constant_time_eq("abc123", "abc123"))
  should.be_false(crypto.constant_time_eq("abc123", "abc124"))
}

pub fn html_helpers_test() {
  html.escape("<a href=\"x\">'&'</a>")
  |> should.equal("&lt;a href=&quot;x&quot;&gt;&#39;&amp;&#39;&lt;/a&gt;")
  html.initials("Maya Chen")
  |> should.equal("MC")
  html.fmt_money2(1250.5)
  |> should.equal("1250.50")
}

fn string_contains(hay: String, needle: String) -> Bool {
  case needle == "" {
    True -> True
    False -> {
      let parts = gleam_str_split(hay, needle)
      case parts {
        [_, _, ..] -> True
        _ -> False
      }
    }
  }
}

import gleam/string

fn gleam_str_split(s: String, sep: String) -> List(String) {
  string.split(s, sep)
}
