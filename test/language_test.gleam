//// What the compiler says about a `.lyngl` file that it can't take: each mistake by its
//// line and in words; and the less common forms that it can.

import gleam/list
import gleam/string
import gleeunit/should
import lyn/compiler
import lyn/lang

fn page(body: String) -> String {
  "module app/p\n\npub fn P() {\n" <> body <> "\n}\n"
}

fn said(source: String) -> String {
  case compiler.compile_source(source, "p.lyngl") {
    Ok(_) -> "it compiles"
    Error(e) -> "line " <> string.inspect(e.line) <> ": " <> e.message
  }
}

pub fn mistakes_are_named_test() {
  let body = fn(code, says) { #(page(code), says) }
  let cases = [
    // the file
    #("module a/b\nmodule c/d", "line 2: `module` comes once"),
    #("module /", "Expected a name such as `shop/pages`"),
    #("pub type X", "line 1: Expected `pub fn`"),
    #("let x = 1", "Expected `module`, `import` or `pub fn`, found `let`"),
    #("import a/b as", "Expected a name after `as`"),
    #("pub fn (", "Expected the function's name"),
    #(
      "pub fn P(a: Int = [..x]) { return 1 }",
      "The default of a must be a constant",
    ),
    #("/// @Admin", "This annotation belongs to nothing"),
    #("/* @Admin */\npub fn p() { return 1 }", "in a line of their own"),
    #("pub fn P() {", "line 1: "),
    // statements
    body("let", "line 5: Expected a name after `let`, found `}`"),
    body("let x: = 1", "Expected a type"),
    body("let x == 1", "Expected `=`"),
    body("const x\nreturn <p>x</p>", "`x` needs a value"),
    body("try { let a = 1 }\nreturn null", "`try` needs a `catch`"),
    body("return <p>x</p> }", "Expected `module`"),
    body("for (const k in {}) { }", "Loop over `Object.keys(…)` with `of`"),
    body("class A", "isn't part of the language"),
    body("save() +2 b", "Unexpected `b`"),
    // values
    body("return 1 = 2", "Only a variable or a property can be given a value"),
    body("return 1 |> 2", "`|>` is followed by a function"),
    body("return await x", "`await` isn't needed"),
    body("return async () => 1", "`async` isn't needed"),
    body("return s.", "Expected a name after `.`"),
    body("return [1 2]", "Expected `,` or `]`, found "),
    body("return `a`", "Join text with `+` or `<>`"),
    body("return \"open", "This text isn't closed"),
    body("return (", "Expected a value, found "),
    body("return case 1 { }", "`case` needs a branch"),
    body("return case 1 { + -> 2 }", "Expected a pattern, found "),
    body("return case 1 { -x -> 2 }", "Expected a number"),
    body("return case 1 { \"a -> 2 }", "This text isn't closed"),
    body("return { a: 1 b: 2 }", "Expected `,` or `}`, found "),
    body("return { \"a: 1 }", "This text isn't closed"),
    body("return { 'a: 1 }", "This text isn't closed"),
    body("return { +: 1 }", "Expected a key, found "),
    // markup
    body("return < >x</ >", "tag"),
    #("pub fn P() {\nreturn <p", "The tag <p> isn't closed"),
    body("return <p +>x</p>", "Unexpected `+` in <p>"),
    body(
      "return <p title=x>x</p>",
      "title= is followed by \"text\" or {a value}",
    ),
    body("return <p title=\"x>x</p>", "This text isn't closed"),
    body("return <p title='x>x</p>", "This text isn't closed"),
    body("return <p>x</b>", "</"),
    body("return <p><!-- x</p>", "This comment isn't closed"),
    body("return <p>{nobody}</p>", "nobody"),
  ]
  list.filter_map(cases, fn(c) {
    let says = said(c.0)
    case string.contains(says, c.1) {
      True -> Error(Nil)
      False -> Ok(#(c.0, c.1, says))
    }
  })
  |> should.equal([])
}

/// Forms that few files have.
pub fn less_common_forms_test() {
  let compiles = fn(source) {
    #(source, said(source)) |> should.equal(#(source, "it compiles"))
  }
  compiles("module app/p\nimport app/other as o\n\nfn a() { return 1 }")
  compiles("// a comment without an end of line")
  compiles(page("return <p title='it is' data-x={'q'}>a<!-- away --> b</p>"))
  compiles(page("let a = { 'b-c': 1, 3: 2, \"d\": 3 }\nreturn <p>{a.d}</p>"))
  compiles(page(
    "let n = state(0)\nreturn <button onClick={() => { while (n < 3) { n++ } do_it(); try { throw \"x\" } catch (e) { n = 0 } finally { n = 1 } for (let i = 0; i < 2; i++) { if (i == 1) break; continue } --n; n -= 1; n ||= 2 }}>x</button>\n}\n\n/// @Server\npub fn do_it() {\nreturn null",
  ))
}

/// Which names a piece of code reads, wherever they stand in it.
pub fn names_in_every_place_test() {
  let assert Ok(file) =
    lang.parse_file(
      page(
        "for (let i = a; i < b; i++) { c() }\nwhile (d) { break }\ntry { e() } catch (x) { f() } finally { g() }\nlet y = case h { q if j -> k _ -> l }\nreturn <><p title={m}>{[...n, { o: p }]}</p>{r ? -s : t[u]}</>",
      ),
      "p.lyngl",
    )
  let assert [def] = file.defs
  let names = lang.block_names(def.body, [])
  list.each(string.split("a b c d e f g h j k l m n p r s t u", " "), fn(n) {
    #(n, list.contains(names, n)) |> should.equal(#(n, True))
  })
}
