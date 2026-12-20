//// The server's evaluator and the browser code come from the same parsed file. Here each
//// expression and each form of `if` is shown by both, and the two must be the same.
//// The app is written to build/same-on-both-sides, over the one of the last run.

import gleam/int
import gleam/list
import gleam/string
import gleeunit/should
import lyn/app
import lyn/ffi
import lyn/json.{type JVal}
import lyn/testing

/// `n` is 3, `s` is " Tea & <b>cup</b> ", `xs` is [3, 10, 1], `o` is { a: 1, b: { c: "x" } }.
const expressions = [
  // order of operations, numbers
  "10 - 4 - 3", "2 + 3 * 4 - 1", "(2 + 3) * 4", "7 / 2", "6 / 2", "1 / 3",
  "-n + 5", "7 % 4", "-7 % 4", "0.1 + 0.2", "1e21", "1 / 0", "-1 / 0", "n / 0",
  "0 * -1.5", "-n * 0", "1 / 3000000", "123456789.125 * 1000", "n * 1.5",
  "100000000000", "1.0", "Math.round(2.5)", "Math.round(-2.5)",
  "Math.floor(-1.5)", "Math.max(1, n, 2)", "(1234.5).toFixed(2)", "Math.abs(-4)",
  // text and numbers together
  "\"1\" + 2", "1 + 2 + \"3\"", "\"a\" <> n", "\"4\" * 2", "s.length",
  "s.trim()", "s.toUpperCase()", "upper(\"é\")",
  "\"a,b,,c\".split(\",\").length", "\"abc\".slice(-2)", "\"abc\".slice(1, 2)",
  "\"abc\".charAt(1)", "\"abc\".includes(\"b\")",
  "\"a-b-c\".replace(\"-\", \"+\")", "\"7\".padStart(3, \"0\")",
  "\"ab\".repeat(3)", "\"abcabc\".indexOf(\"c\")", "\"𝒳y\".length",
  // truth, comparisons, missing things
  "n > 2 && \"yes\"", "0 || \"zero\"", "0 ?? \"zero\"", "null ?? \"none\"",
  "\"\" || \"empty\"", "!n", "!!n", "1 == \"1\"", "1 === \"1\"", "null == false",
  "\"b\" > \"a\"", "\"10\" < \"9\"", "10 < \"9\"", "o.b.c", "o.nothing",
  "o.b?.c", "o.nothing?.x", "o[\"a\"]", "xs[1]", "xs[9]", "true", "false",
  "null", "n == 3 ? \"three\" : \"other\"",
  // lists and objects
  "xs.length", "xs.map(x => x * 2).join(\"-\")", "xs.filter(x => x > 2).length",
  "xs.reduce((a, b) => a + b, 0)", "xs.find(x => x > 5)", "xs.some(x => x > 5)",
  "xs.every(x => x > 5)", "xs.indexOf(10)", "xs.includes(1)",
  "[...xs].sort().join()", "[...xs].sort((a, b) => a - b).join()",
  "[...xs].reverse().join(\" \")", "xs.slice(0, 2).join()",
  "xs.concat([4]).join()", "[1, [2, 3]].join()", "xs",
  "[\"a\", null, true, \"b\"]", "Object.keys(o).join()",
  "Object.values({ p: 1, q: 2 }).join()", "{ ...o, a: 2 }.a",
  "JSON.stringify(o)", "Object.entries({ p: 1 }).length",
  // Gleam's own
  "case n { 1 | 2 -> \"few\" 3 -> \"three\" _ -> \"many\" }",
  "case s { x if n > 5 -> x _ -> \"else\" }",
  "case n > 1 { True -> \"t\" False -> \"f\" }", "s |> upper",
  "\"x\" <> \"y\" |> upper", "is_null(o.nothing)", "not(n == 3)",
  // the app's helpers
  "fmtMoney(1234567.8)", "fmt(1234.5)", "fmtPhp(-12.345)",
  "initials(\"Ana Maria Cruz\")", "Number(\"12.50\")", "Number(\"\")",
  "Number(\"x\") || 0", "parseInt(\"42px\")", "String(null)", "String([1, 2])",
  "encodeURIComponent(\"a b&é/\")", "shared(n)",
]

/// A name, declarations, and what is returned. `n` goes from 0 to 1 to 2.
const ifs = [
  #("IfReturn", "if n == 1 { return <b>one</b> }", "<i>{n}</i>"),
  #(
    "IfElse",
    "if n == 1 { return <b>one</b> } else if n == 2 { return <u>two</u> } else { return <s>none</s> }",
    "null",
  ),
  #(
    "IfAssign",
    "let t = \"a\"\n if n > 0 { t = \"b\" } else { t = \"c\" }",
    "<i>{t}</i>",
  ),
  #(
    "IfStep",
    "let t = 1\n if (n === 2) t = t + 5;\n if (n >= 1) { t++ }",
    "<i class={\"c\" + t}>{t}</i>",
  ),
  #(
    "CaseView",
    "let t = case n { 0 -> \"zero\" 1 -> \"one\" _ -> \"many\" }",
    "<i>{t}</i>",
  ),
  #("CondView", "", "n == 1 ? <b>one</b> : <i>other</i>"),
  #(
    "Spaces",
    "",
    "<div>\n  {n} {n + 1} <b>x</b> <i>y</i>\n  <u>z</u> {n == 1 ? <b>one</b> : null} end\n</div>",
  ),
  #(
    "CondInside",
    "",
    "<div>{n == 1 ? <b>one</b> : null}<p>{n > 0 && <u>more</u>}</p></div>",
  ),
  #(
    "IfFromLet",
    "let big = n > 1\n if big { return <b>big</b> }",
    "<i>small</i>",
  ),
  #(
    "Nested",
    "",
    "<div><Leaf label={\"n is \" + n} />{n == 1 ? <Leaf label=\"one\" /> : null}</div>",
  ),
  #(
    "Loop",
    "let all = []\n for (const x of [1, 2, 3]) { if (x > n) all = [...all, x]; }",
    "<ul>{all.map(x => <li key={x}>{x}</li>)}</ul>",
  ),
  // state that the body computes
  #(
    "StateIf",
    "let t = state(\"a\")\n if n > 0 { t = \"b\" } else { t = \"c\" }",
    "<i>{t}</i>",
  ),
  #(
    "StateSteps",
    "let t = state(1)\n t++\n if n == 2 { t += n }\n let u = state(0)\n u = t * 10",
    "<i title={\"t\" + t}>{u}</i>",
  ),
  #(
    "StateLet",
    "let t = state(\"low\")\n let t = case n > 1 { True -> \"high\" False -> t }\n let t = t + \"!\"",
    "<i>{t}</i>",
  ),
  #(
    "StateBetween",
    "let t = state(n)\n let first = <b>{t}</b>\n let f = x => x + t\n let t = t + 1\n let g = [1, 2].map(t => t * 2)",
    "<i>{first}{t}{f(10)}{g.join()}</i>",
  ),
  #("PlainLet", "let t = \"a\"\n let t = n > 0 ? t + n : t", "<i>{t}</i>"),
  #("StateOnce", "let t = state(\"x\")\n if v > 9 { t = \"y\" }", "<i>{t}</i>"),
]

/// The markup without the marks by which the browser code finds its places.
const seen =
  "const bare = e => e.innerHTML.replace(/<!--.*?-->/g, '').replace(/<script[^]*?<\\/script>/g, '').replace(/ data-pe[a-z-]*(=\"[^\"]*\")?/g, '').replace(/<\\/?lyn-slot[^>]*>/g, '');\n"

fn texts(v: JVal) -> List(String) {
  list.map(json.as_list(v), json.as_str)
}

fn differences(
  names: List(String),
  server: List(String),
  browser: List(String),
) -> List(#(String, #(String, String))) {
  list.length(server) |> should.equal(list.length(names))
  list.length(browser) |> should.equal(list.length(names))
  list.zip(names, list.zip(server, browser))
  |> list.filter(fn(x) { x.1.0 != x.1.1 })
}

pub fn server_and_browser_agree_test() {
  let dir = ffi.cwd() <> "/build/same-on-both-sides"
  let write = fn(name, text) {
    ffi.write_file_utf8(dir <> "/" <> name, text) |> should.be_ok
  }
  write("lyn.json", "{\"sources\":[\"ui\"],\"pages\":\"ui/pages\"}")
  let rows =
    list.map(expressions, fn(e) { "<p>{" <> e <> "}</p>\n" }) |> string.concat
  write(
    "ui/pages/index.lyngl",
    "fn shared(x) { return x * 2 + \"!\" }\n"
      <> "pub fn All() {\n let tick = state(0)\n let n = state(3)\n"
      <> " let s = state(\" Tea & <b>cup</b> \")\n let xs = state([3, 10, 1])\n"
      <> " let o = state({ a: 1, b: { c: \"x\" } })\n"
      <> " if tick == 99 { return null }\n return (<div>\n{tick == 1 ? <i>away</i> : <div>"
      <> rows
      <> "</div>}<button id=\"again\" onClick={() => tick = tick + 1}>x</button></div>)\n}\n",
  )
  let parts =
    list.map(ifs, fn(f) {
      "pub fn "
      <> f.0
      <> "(v: Int) {\n let n = context(\"n\", v)\n "
      <> f.1
      <> "\n return ("
      <> f.2
      <> ")\n}\n"
    })
    |> string.concat
  write(
    "ui/parts.lyngl",
    "module t/parts\n"
      <> "pub fn Leaf(label: String) { let open = state(false) return <em title={label} onClick={() => open = !open}>{label}{open ? \"+\" : \"-\"}</em> }\n"
      <> "pub fn Next(v: Int) { let n = context(\"n\", v) return <button id=\"next\" onClick={() => n = (n + 1) % 3}>next</button> }\n"
      <> parts,
  )
  let names = list.map(ifs, fn(f) { f.0 })
  let sections =
    list.map(names, fn(n) { "<section><" <> n <> " v={v} /></section>" })
    |> string.concat
  write(
    "ui/pages/ifs.lyngl",
    "import t/parts.{Next, "
      <> string.join(names, ", ")
      <> "}\npub fn Ifs(v: Int = 0) { return <div><Next v={v} />"
      <> sections
      <> "</div> }\n",
  )
  let aid = app.create(dir)
  app.boot(aid) |> should.equal(Ok(Nil))
  let tc = testing.client(aid)
  let run = fn(path, script) {
    let page = testing.get(tc, path)
    page.status |> should.equal(200)
    let assert Ok(answer) =
      testing.browser_eval([#(path, page)], path, [], seen <> script)
    json.get(answer, "errors") |> should.equal(json.JArr([]))
    json.get(answer, "result")
  }

  // expressions: as the server sent them, and drawn again by the browser
  let found =
    run(
      "/",
      "const all = () => b.$$('p').map(bare); const before = all();"
        <> " const click = async () => { b.$('#again').dispatchEvent({ type: 'click' }); await settle(15); };"
        <> " await click(); const away = b.$$('p').length; await click();"
        <> " return { before, away, after: all() };",
    )
  json.get(found, "away") |> should.equal(json.JInt(0))
  differences(
    expressions,
    texts(json.get(found, "before")),
    texts(json.get(found, "after")),
  )
  |> should.equal([])

  // ifs: the browser goes from 0 to 1, 2 and 0 again
  let all = "b.$$('section').map(x => bare(x))"
  let steps =
    run(
      "/ifs",
      "const out = ["
        <> all
        <> "]; for (let i = 0; i < 3; i++) { b.$('#next').dispatchEvent({ type: 'click' }); await settle(15); out.push("
        <> all
        <> "); } return out;",
    )
    |> json.as_list
  list.length(steps) |> should.equal(4)
  list.index_map(steps, fn(browser, v) {
    let server = run("/ifs?v=" <> int.to_string(v % 3), "return " <> all <> ";")
    differences(names, texts(server), texts(browser))
  })
  |> should.equal([[], [], [], []])
}
