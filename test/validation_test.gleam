import gleam/list
import gleeunit/should
import lyn/json.{JInt, JObj, JStr}
import lyn/validation

fn says(value, rules) {
  case validation.validate(JObj([#("x", value)]), [#("x", rules)]) {
    Ok(_) -> []
    Error(errs) -> list.map(errs, fn(e) { e.1 })
  }
}

pub fn text_is_counted_and_numbers_are_compared_test() {
  says(JStr("99999"), "required|min:8")
  |> should.equal(["x must be at least 8 characters"])
  says(JStr("999"), "max:140") |> should.equal([])
  says(JStr("999"), "int|max:140") |> should.equal(["x must be at most 140"])
  says(JInt(999), "max:140") |> should.equal(["x must be at most 140"])
  says(JStr("0.5"), "numeric|min:1") |> should.equal(["x must be at least 1"])
  says(JStr("2"), "numeric|min:1.5") |> should.equal([])
  says(JStr("Grüße"), "max:5") |> should.equal([])
}

pub fn an_empty_field_fails_only_required_test() {
  says(JStr(" "), "required|min:2") |> should.equal(["x is required"])
  says(JStr(""), "min:2|email|url|int|in:a,b") |> should.equal([])
}

pub fn the_other_rules_test() {
  says(JStr("a b@c.d"), "email") |> should.equal(["x must be a valid email"])
  says(JStr("javascript:x"), "url") |> should.equal(["x must be a valid URL"])
  says(JStr("c"), "in:a,b") |> should.equal(["x must be one of: a,b"])
  says(JStr("1.5"), "int") |> should.equal(["x must be an integer"])
}

pub fn csv_survives_a_round_trip_test() {
  let rows = [["a,b", "say \"hi\""], ["two\nlines", "Grüße"]]
  let text =
    validation.csv_row(["one", "two"])
    <> "\r\n"
    <> list.fold(rows, "", fn(t, r) { t <> validation.csv_row(r) <> "\r\n" })
  validation.csv_parse(text) |> should.equal(#(["one", "two"], rows))
}

pub fn csv_cells_are_not_formulas_test() {
  validation.csv_row(["=1+1", "@x", "-5", "+3.5", "-a", "a=b", "\t=1"])
  |> should.equal("'=1+1,'@x,-5,+3.5,'-a,a=b,'\t=1")
}

/// What is checked is what the app stores: a line end behind an address is part of it.
pub fn a_value_is_checked_as_it_is_test() {
  let wrong = fn(value, rules) {
    #(value, rules, says(JStr(value), rules) != [])
    |> should.equal(#(value, rules, True))
  }
  wrong("a@b.example\n", "email")
  wrong(" a@b.example", "email")
  wrong("https://b.example/\n", "url")
  wrong("https://", "url")
  wrong("javascript:https://b.example", "url")
  wrong("red\n", "in:red,blue")
  wrong("ab  ", "max:3")
  wrong("       a", "min:8")
  list.each(
    [
      #("a@b.example", "email"),
      #("https://b.example/a?b=c", "url"),
      #("red", "in:red,blue"),
      #(" 12 ", "int|max:12"),
      #(" ", "email|url|in:a|max:0|int"),
    ],
    fn(c) { says(JStr(c.0), c.1) |> should.equal([]) },
  )
}
