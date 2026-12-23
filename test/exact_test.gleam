//// A sign with a mark after it is still that sign to a browser, a file system and a database, although people see one
//// character. (`gleam/string` sees one character, too.)

import gleam/list
import gleam/string
import gleeunit/should
import lyn/app
import lyn/batteries
import lyn/exact
import lyn/ffi
import lyn/html
import lyn/json.{JStr}
import lyn/ssr
import lyn/testing

const marks = ["\u{0301}", "\u{FE0F}", "\u{200D}", "\u{0308}\u{0301}"]

pub fn functions_see_every_sign_test() {
  use m <- list.each(marks)
  exact.replace("a\"" <> m <> "b\"", "\"", "!")
  |> should.equal("a!" <> m <> "b!")
  exact.split("../" <> m <> "x/y", "/")
  |> should.equal(["..", m <> "x", "y"])
  exact.split_once("a?" <> m <> "b?c", "?")
  |> should.equal(Ok(#("a", m <> "b?c")))
  exact.contains("a/" <> m, "/") |> should.be_true
  exact.drop_start("ab/" <> m <> "x", 3) |> should.equal(m <> "x")
  exact.drop_end(m <> "x/" <> m, list.length(string.to_utf_codepoints(m)))
  |> should.equal(m <> "x/")
  exact.pop("\"" <> m) |> should.equal(Ok(#("\"", m)))
}

pub fn functions_work_as_those_of_gleam_test() {
  use s <- list.each(["", "a", "aXbX", "XX", "é😀x", "abc", "a\nb", "😀X😀"])
  exact.replace(s, "X", "-") |> should.equal(string.replace(s, "X", "-"))
  exact.replace(s, "", "-") |> should.equal(s)
  exact.split(s, "X") |> should.equal(string.split(s, "X"))
  exact.split(s, "") |> should.equal(string.split(s, ""))
  exact.split_once(s, "X") |> should.equal(string.split_once(s, "X"))
  exact.split_once(s, "") |> should.equal(Error(Nil))
  exact.contains(s, "X") |> should.equal(string.contains(s, "X"))
  exact.contains(s, "") |> should.be_true
  exact.length(s) |> should.equal(string.length(s))
  exact.pop(s) |> should.equal(string.pop_grapheme(s))
  exact.signs(s) |> should.equal(string.to_graphemes(s))
  list.each([-9, -2, -1, 0, 1, 2, 3, 9], fn(n) {
    exact.drop_start(s, n) |> should.equal(string.drop_start(s, n))
    exact.drop_end(s, n) |> should.equal(string.drop_end(s, n))
    list.each([-1, 0, 1, 2, 9], fn(l) {
      exact.slice(s, n, l) |> should.equal(string.slice(s, n, l))
    })
  })
}

/// What a visitor sends stays inside its attribute, whatever follows the quote.
pub fn a_quote_with_a_mark_stays_in_its_attribute_test() {
  let dir = "build/lyn-gleam-marks-page"
  let assert Ok(_) = ffi.mkdir_p(dir <> "/ui/pages")
  let assert Ok(_) =
    ffi.write_file_bin(
      dir <> "/ui/pages/find.lyngl",
      ffi.bin_from_utf8(
        "module app/pages\n\npub fn FindPage() {\n  let q = call(\"typed\")\n  return <main><input value={q} title={q} /><a href={q}>x</a><p>{q}</p></main>\n}\n",
      ),
    )
  ssr.register_fn("typed", fn(_) { JStr("") })
  let id = app.create(dir)
  app.boot(id) |> should.be_ok
  let client = testing.client(id)
  use m <- list.each(marks)
  ssr.register_fn("typed", fn(_) { JStr("a\"" <> m <> " data-x='" <> m) })
  let res = testing.get(client, "/find")
  res.status |> should.equal(200)
  let page = testing.body_str(res)
  exact.contains(page, "value=\"a&quot;" <> m <> " data-x=&#39;" <> m <> "\"")
  |> should.be_true
  exact.contains(page, "\"" <> m) |> should.be_false
  exact.contains(page, "'" <> m) |> should.be_false
}

pub fn addresses_and_paths_with_marks_test() {
  use m <- list.each(marks)
  html.escape("<" <> m <> "&" <> m) |> should.equal("&lt;" <> m <> "&amp;" <> m)
  html.canonical_path("/a/../" <> m <> "x/../../y") |> should.equal("/y")
  html.safe_redirect_location("//" <> m <> "other.example") |> should.be_error
  html.safe_redirect_location("/\\" <> m <> "other.example") |> should.be_error
}

/// A key can't leave its folder.
pub fn a_storage_key_with_marks_stays_in_the_folder_test() {
  let top = "build/lyn-gleam-marks"
  batteries.storage_register_local("marks", top <> "/disk", "", "")
  list.each(marks, fn(m) {
    list.each(["../" <> m <> "x", "a/../../" <> m <> "x"], fn(key) {
      let _ = batteries.storage_put("marks", key, <<"x">>)
      ffi.file_exists(top <> "/" <> m <> "x") |> should.be_false
    })
  })
  ffi.rm_rf(top)
  Nil
}
