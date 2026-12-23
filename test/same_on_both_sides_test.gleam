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
  "JSON.stringify(o)", "JSON.stringify(o.nothing)",
  "JSON.stringify([o.nothing])", "JSON.stringify({ a: o.nothing })",
  "Object.entries({ p: 1 }).length",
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
  // characters and numbers by their code
  "\"\\u{1F600}!\"", "\"\\u00e9\\uD83D\\uDE00\"", "\"a\\tb\\n\".length",
  "0xFF + 1", "1_000 + 1", "1.5e3",
  // kinds, and what is the same as what
  "typeof n", "typeof s", "typeof xs", "typeof null", "typeof o.nothing",
  "typeof true", "typeof (x => x)", "null == o.nothing", "null === o.nothing",
  "true == 1", "[1] == 1", "[3, 1] == \"3,1\"", "o == \"[object Object]\"",
  "xs == xs", "\"\" + o", "true + 1", "null + 1", "\"\" + null + o.nothing",
  "true && false", "+\"7\"", "+\"\"", "+true", "\"5\" - 2", "\"x\" * 2",
  "5 % 2.5", "[] + 1", "1.5 === 1.5", "1 < \"x\"",
  // more of lists
  "xs.at(-1)", "xs.at(0)", "xs.at(9)", "xs.findIndex(x => x == 1)",
  "xs.findIndex(x => x == 7)", "xs.find(x => x > 50)", "xs.indexOf(7)",
  "xs.flatMap(x => [x, x + 1]).join()", "[1, [2, [3]]].flat().length",
  "xs.reduce((a, b) => a + b)", "[].reduce((a, b) => a + b, \"none\")",
  "xs.toString()", "[1, null, 2].join(\"-\")", "xs.slice(-2).join()",
  "xs.map((x, i) => i + \":\" + x).join()", "[true, false].join()",
  "[2, 1].sort((a, b) => 0).join()", "[...\"añ𝒳\"].join(\"-\")",
  // more of text
  "s.trimStart()", "s.trimEnd()", "\"abc\".at(-1)", "\"abc\".at(5)",
  "\"abc\".charAt(7)", "\"abc\".charAt(-1)", "\"a\".padEnd(3, \"xy\")",
  "\"a\".padEnd(3) + \"|\"", "\"a\".padStart(3) + \"|\"",
  "\"abcd\".padStart(2, \"x\")", "\"abc\".startsWith(\"ab\")",
  "\"abc\".endsWith(\"bc\")", "\"abc\".indexOf(\"z\")",
  "\"a-b\".replace(\"x\", \"y\")", "\"a-b-c\".replaceAll(\"-\", \"\")",
  "\"abcd\".substring(3, 1)", "\"abcd\".substring(-2, 2)",
  "\"abcd\".substring(2)", "\"a\".concat(\"b\", 1)", "s.toString()",
  "\"abc\".split(\"\").join(\"-\")", "\"abc\".split().length", "lower(\"ÀB\")",
  "\"ÀB\".toLowerCase()", "(12).toString()", "(1.25).toFixed(1)",
  "(2).toFixed()",
  // more of numbers
  "Math.ceil(1.2)", "Math.ceil(-1.2)", "Math.trunc(-1.7)", "Math.sign(-3)",
  "Math.sign(0)", "Math.sign(4)", "Math.sqrt(9)", "Math.sqrt(-1)",
  "Math.pow(2, 10)", "Math.pow(2, -1)", "Math.pow(\"x\", 2)",
  "Math.min(4, n, 9)", "parseFloat(\"1.5e2kg\")", "parseFloat(\"kg\")",
  "isNaN(\"x\")", "isNaN(\"4\")", "Boolean(\"\")", "Boolean(\"0\")",
  "Number(true)", "Number(null)", "Number()", "String()", "Number(\" 12 \")",
  "Number(\"0x1f\")", "parseInt(\"x\")",
  // more of objects
  "Object.assign({ a: 1 }, { a: 2, c: 3 }).a", "Array.isArray(xs)",
  "Array.isArray(o)", "Object.keys([5, 6]).join()", "Object.keys({}).length",
  "JSON.stringify({ a: null, b: o.nothing, c: [1.5, \"é\\n\"] })",
  "{ a: 1, \"b c\": 2, 3: 4 }[\"b c\"]", "{ n }.n", "{ 'q': 1 }['q']",
  "((a, b) => b)(1)", "((a) => { let b = a * 2 return b + 1 })(4)",
  "o?.b?.c?.toUpperCase()", "o.nothing?.toUpperCase()",
  // patterns
  "case -n { -3 -> \"minus\" _ -> \"else\" }",
  "case n - 3.5 { -0.5 -> \"half\" _ -> \"else\" }",
  "case o.b.c { \"y\" -> 1 \"x\" -> 2 _ -> 3 }",
  "case o.nothing { Nil -> \"nil\" _ -> \"some\" }",
  "case n { x if x > 5 -> \"big\" x if x > 2 -> { \"mid\" } _ -> \"small\" }",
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
  #(
    "Counted",
    "let t = \"\"\n for (let i = 0; i < 6; i++) { if (i == 1) continue; if (i > 3 + n) { break } t += i }",
    "<i>{t}</i>",
  ),
  #(
    "WhileLoop",
    "let i = 10\n let t = 0\n while (i > n) { i -= 2; if (i == 4) { continue } t = t + i; if (t > 14) break }",
    "<i>{t} {i}</i>",
  ),
  #(
    "Assigns",
    "let a = n\n a *= 3\n a /= 2\n let b = null\n b ??= n\n let c = 0\n c ||= n + 1\n let d = n\n d &&= \"set\"\n let e = 5\n --e",
    "<i>{a} {b} {c} {d} {e}</i>",
  ),
  #(
    "ReturnInLoop",
    "for (const x of [5, 1, 2]) { if (x == n) { return <b>found {x}</b> } }",
    "<i>none</i>",
  ),
  #(
    "Attributes",
    "",
    "<div><a aria-busy={n == 1} class={[\"a\", n == 1 && \"b\"]} style={{ color: \"red\", width: n }}>x</a><input type=\"text\" disabled /></div>",
  ),
  #(
    "Lists",
    "",
    "<div>{[1, 2].map(x => <><b>{x}</b>{n}</>)}{[n, null, false, \"t\"]}{n == 2 ? <><i>f</i>g</> : \"h\"}</div>",
  ),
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
