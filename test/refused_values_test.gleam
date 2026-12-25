//// What stands behind a condition: a value that the server's part of the condition refuses isn't
//// in the page, in no form, and after the state changed the browser shows what the server would.

import bench
import gleam/int
import gleam/list
import gleam/string
import gleeunit/should
import lyn/compiler
import lyn/json.{type JVal, JArr, JBool, JInt, JObj, JStr}
import lyn/ssr
import lyn/testing

/// A name, declarations, markup, and what may be in the page when `may` is false. `n` is state
/// (0, and 9 after a press), `kind` is "two", `a` `b` `c` are values of the server's.
const forms = [
  #("Fa", "", "{may && n < 5 ? a : \"\"}", ""),
  #("Fa2", "", "{case may && n < 5 { True -> a False -> \"\" }}", ""),
  #("Fb", "", "{n < 5 && may ? a : \"\"}", ""),
  #("Fb2", "", "{case n < 5 && may { True -> a _ -> \"\" }}", ""),
  #("Fc", "", "{!may || n > 5 ? \"\" : a}", ""),
  #("Fc2", "", "{case !may || n > 5 { True -> \"\" False -> a }}", ""),
  #("Fc3", "", "{case n > 5 || !may { True -> \"\" _ -> a }}", ""),
  #("Fc4", "", "{case not(may) || n > 5 { True -> \"\" _ -> a }}", ""),
  #("Fd", "", "{may ? (n < 5 ? a : \"later\") : \"no\"}", ""),
  #(
    "Fd2",
    "",
    "{case n < 5 { True -> case may { True -> a False -> \"no\" } False -> \"later\" }}",
    "",
  ),
  #("Fe", "", "<b title={may && n < 5 ? a : \"no\"}>{n}</b>", ""),
  #("Ff", "", "{may && <u class=\"x\" onClick={fn() { m = a }}>{n}</u>}", ""),
  #("Ff2", "", "<u onClick={fn() { if may { m = a } }}>{n}</u>", ""),
  #(
    "Ff3",
    "fn keep() { if !may { return } m = a }",
    "<u onClick={keep}>{n}</u>",
    "",
  ),
  #("Fg", "if !may { return <main><b>no</b></main> }", "{n < 5 ? a : \"\"}", ""),
  #("Fg2", "if n > 5 || !may { return <main><b>no</b></main> }", "{a}", ""),
  #("Fh", "let show = may && n < 5", "{show ? a : \"\"}", ""),
  #("Fh2", "let show = n < 5 && may", "{show && <b title={a}>{a}</b>}", ""),
  #("Fh3", "let show = n < 5 && may", "{show == true ? a : \"no\"}", ""),
  #("Fh4", "let text = n < 5 && may ? a : \"none\"", "{text}", ""),
  #(
    "Fi",
    "let show = False\n if n < 5 { if may { show = True } }",
    "{show ? a : \"\"}",
    "",
  ),
  #(
    "Fj",
    "",
    "{n < 5 ? (kind == \"one\" ? a : kind == \"two\" ? b : c) : \"\"}",
    "B",
  ),
  #(
    "Fj2",
    "",
    "{case n < 5 { True -> case kind { \"one\" -> a \"two\" -> b _ -> c } False -> \"\" }}",
    "B",
  ),
  #(
    "Fj3",
    "",
    "{case kind { \"one\" -> a x if n < 5 && x == \"two\" -> b _ -> may ? c : \"\" }}",
    "B",
  ),
  #(
    "Fk",
    "",
    "{rows.map(r => may && n < 5 ? <b key={r.id}>{a}</b> : \"\")}",
    "",
  ),
  #(
    "Fk2",
    "",
    "{rows.map(r => r.sees && n < 5 ? <b key={r.id}>{a}</b> : <i key={r.id}>{r.id}</i>)}",
    "",
  ),
  #(
    "Fk3",
    "",
    "{rows.filter(r => r.id > n - 5).map(r => r.sees ? <b key={r.id}>{a}</b> : <i key={r.id}>{r.id}</i>)}",
    "",
  ),
  #(
    "Fk4",
    "let shown = rows.filter(r => r.id > n - 5)",
    "{shown.map(fn(r) { let ok = r.sees && r.open\n if !ok { return <i key={r.id}>{n}</i> }\n return <b key={r.id}>{a}</b> })}",
    "",
  ),
  #(
    "Fk5",
    "fn row(r) { if !r.sees { return \"-\" } return a }",
    "{rows.map(r => <p key={r.id}>{row(r)}{n}</p>)}",
    "",
  ),
  #(
    "Fk6",
    "",
    "{rows.map(r => <p key={r.id}>{r.tags.map(t => t == \"x\" && r.sees ? <b key={t}>{a}{n}</b> : t)}</p>)}",
    "",
  ),
  #(
    "Fk7",
    "",
    "{(n < 5 ? rows : rows.slice(1)).map((r, i) => <b key={r.id}>{i}{r.sees ? a : \"-\"}</b>)}",
    "",
  ),
  #("Fl", "let pair = a + b", "{may && n < 5 ? pair : \"\"}", ""),
  #("Fn", "", "{n}", ""),
  #(
    "Fm",
    "let x = \"\"\n if n < 5 { if kind == \"one\" { x = a } else if kind == \"two\" { x = b } else { x = c } }",
    "{x}",
    "B",
  ),
  #("Fo", "", "{may ? a : b}{n}", "B"),
  #(
    "Fk8",
    "",
    "{((n < 5 ? rows : Nil) || rows.concat(rows.slice(9))).map(r => <b key={r.id}>{r.sees ? a : n}</b>)}",
    "",
  ),
  #(
    "Fk9",
    "",
    "{rows.concat(n < 5 ? rows.slice(9) : Nil, rows.slice(9)).map((r, i) => <b key={i}>{r == Nil ? b : n}</b>)}",
    "B",
  ),
  #(
    "Fk10",
    "",
    "{[..rows].map(r => <b key={r.id}>{r.sees && n < 5 ? a : n}</b>)}",
    "",
  ),
  #(
    "Fi5",
    "",
    "{(n < 5 ? may : False) ? a : \"\"}{((n < 5 && may) ?? False) ? a : \"\"}",
    "",
  ),
  #("Fh5", "let show = !(n > 5 || !may)", "{show ? a : \"\"}", ""),
  #("Fp", "", "{n < 5 ? <Badge code={a} ok={may} /> : <i>later</i>}", ""),
  #("Fp2", "", "{n < 5 ? <i>first</i> : <Badge code={a} ok={may} />}", ""),
  #(
    "Fp3",
    "",
    "<div><Badge code={a} ok={may} /><Badge code={b} ok={True} />{n}</div>",
    "B",
  ),
  #(
    "Fp4",
    "",
    "{rows.map(r => <Badge key={r.id} code={a} ok={r.sees} />)}{n}",
    "",
  ),
  #(
    "Fq",
    "let x = \"\"\n if n < 5 { if may { x = \"y\" + a } else { x = \"no\" } }",
    "{x}",
    "",
  ),
  #(
    "Fr",
    "let x = \"none\"\n if may { x = a }\n if n > 5 { x = \"\" }",
    "{x}",
    "",
  ),
  #("Fs", "if !may { return <main><p>no</p></main> }", "{a}{n}", ""),
  #("Ft", "let x = \"none\"\n if may { x = a }", "<b>{x} {n}</b>", ""),
  #("Fu", "", "{(may && n < 5 && a) || \"no\"}", ""),
  #("Fv", "", "{[\"x\", ...(may && n < 5 ? [a] : [])].join(\"-\")}", ""),
  #(
    "Fw",
    "fn label(ok, what) { return ok ? upper(what) : \"none\" }",
    "{label(may && n < 5, \"x\")}{may && n < 5 ? label(True, a) : \"\"}",
    "",
  ),
  #("Fx", "let allowed = n < 5 && may", "{allowed ? a : \"\"}", ""),
  #("Fy", "", "<b permission=\"codes.see\">{a}{n}</b>", ""),
  #("Fz", "", "{may && n < 5 ? <b title={a}>{n}{a}</b> : \"\"}", ""),
  #(
    "Fz2",
    "let t = \"\"\n for (const r of rows) { if r.open { t = t + r.id } }",
    "{may && n < 5 ? t + a : t}",
    "",
  ),
]

const places = ["Own", "Given", "Outer"]

/// Each form with its values asked for by itself, as parameters, and inside a component with state.
fn parts(name: String, before: String, markup: String) -> String {
  let asked =
    ["a", "b", "c"]
    |> list.map(fn(x) {
      " let "
      <> x
      <> " = prop(call(\"secret\", \""
      <> name
      <> string.uppercase(x)
      <> "\"))\n"
    })
    |> string.concat
    <> " let kind = prop(\"two\")\n let rows = prop(call(\"rows\", may))\n"
  let inner =
    " let n = state(from)\n let m = state(\"\")\n "
    <> before
    <> "\n return <main><button class=\"go\" onClick={fn() { n = n < 5 ? 9 : 0 }}>{n}</button><em>{m}</em>"
    <> markup
    <> "</main>\n}\n"
  let params =
    "may: Bool, from: Int, a: String, b: String, c: String, kind: String, rows: List"
  let given =
    " may={may} from={from} a={a} b={b} c={c} kind={kind} rows={rows} />"
  string.concat([
    "pub fn Own", name, "(may: Bool, from: Int) {\n", asked, inner, "pub fn In",
    name, "(", params, ") {\n", inner, "pub fn Given", name,
    "(may: Bool, from: Int) {\n", asked, " return <In", name, given,
    "\n}\npub fn Outer", name, "(may: Bool, from: Int) {\n let up = state(0)\n",
    asked,
    " return <div><button class=\"up\" onClick={fn() { up = up + 1 }}>{up}</button><In",
    name, given, "</div>\n}\n",
  ])
}

fn page(place: String) -> String {
  let all = list.map(forms, fn(f) { place <> f.0 })
  "import app/parts.{"
  <> string.join(all, ", ")
  <> "}\npub fn Page"
  <> place
  <> "(may: Bool = False, from: Int = 0) { return <div>"
  <> string.concat(
    list.map(all, fn(n) {
      "<section><" <> n <> " may={may} from={from} /></section>"
    }),
  )
  <> "</div> }\n"
}

fn functions() -> Nil {
  ssr.register_fn("secret", fn(args) {
    let assert [JStr(name)] = args
    JStr("SECRET-" <> name <> ".")
  })
  ssr.register_fn("rows", fn(args) {
    let row = fn(id, open, tags) {
      JObj([
        #("id", JInt(id)),
        #("open", JBool(open)),
        #("sees", JBool(open && args == [JBool(True)])),
        #("tags", JArr(list.map(tags, JStr))),
      ])
    }
    JArr([row(1, True, ["x", "y"]), row(2, False, []), row(7, True, ["x"])])
  })
}

/// What a person sees in each section.
const seen =
  "const all = () => b.$$('section').map(e => e.innerHTML.replace(/<!--.*?-->/g, '').replace(/<script[^]*?<\\/script>/g, '').replace(/ data-pe[a-z-]*(=\"[^\"]*\")?/g, '').replace(/<\\/?lyn-slot[^>]*>/g, '').replace(/(<button class=\"up\">)\\d/, '$1'));\n"

fn texts(v: JVal) -> List(String) {
  list.map(json.as_list(v), json.as_str)
}

pub fn what_the_server_refuses_is_not_sent_test() {
  use b <- bench.with(
    "refused",
    [
      #("lyn.json", "{}"),
      #(
        "ui/parts.lyngl",
        "module app/parts\n\npub fn Badge(code: String, ok: Bool = False) {\n let seen = state(0)\n return <b onClick={fn() { seen = seen + 1 }}>{ok ? code : \"hidden\"}{seen}</b>\n}\n"
          <> string.concat(list.map(forms, fn(f) { parts(f.0, f.1, f.2) })),
      ),
      ..list.map(places, fn(p) {
        #("ui/pages/" <> string.lowercase(p) <> ".lyngl", page(p))
      })
    ],
    fn(_) { functions() },
  )
  use place <- list.each(places)
  use may <- list.each(["true", "false"])
  let open = fn(from) {
    let url =
      "/"
      <> string.lowercase(place)
      <> "?may="
      <> may
      <> "&from="
      <> int.to_string(from)
    let page = testing.get(b.tc, url)
    page.status |> should.equal(200)
    let source = testing.body_str(page)
    // what isn't allowed is nowhere in the page
    list.flat_map(forms, fn(f) {
      list.filter_map(["A", "B", "C"], fn(x) {
        case
          may == "false"
          && !string.contains(f.3, x)
          && string.contains(source, "SECRET-" <> f.0 <> x <> ".")
        {
          True -> Ok(#(place, from, f.0, x))
          False -> Error(Nil)
        }
      })
    })
    |> should.equal([])
    let assert Ok(answer) =
      testing.browser_eval(
        [#(url, page)],
        url,
        [],
        seen
          <> "const press = async what => { for (const e of b.$$(what)) e.dispatchEvent({ type: 'click', bubbles: true, target: e }); await settle(20); };\n"
          <> "const out = [all()]; await press('button.up'); out.push(all()); await press('button.go'); out.push(all()); await press('button.go'); out.push(all()); return out;",
      )
    json.get(answer, "errors") |> should.equal(JArr([]))
    list.map(json.as_list(json.get(answer, "result")), texts)
  }
  let assert [first, upped, later, again] = open(0)
  let assert [first9, upped9, later9, again9] = open(9)
  let compare = fn(what, browser, server) {
    #(list.length(browser), list.length(server))
    |> should.equal(#(list.length(forms), list.length(forms)))
    list.zip(forms, list.zip(browser, server))
    |> list.filter(fn(x) { x.1.0 != x.1.1 })
    |> list.map(fn(x) { #(place, may, what, x.0.0, x.1) })
    |> should.equal([])
  }
  // Each press: what the server shows when it starts there. (Without a button it stays.)
  let there = fn(own, other) {
    list.map2(own, other, fn(a, b) {
      case string.contains(a, "class=\"go\"") {
        True -> b
        False -> a
      }
    })
  }
  compare("up", upped, first)
  compare("0 to 9", later, there(first, first9))
  compare("and back", again, there(later, first))
  compare("up at 9", upped9, first9)
  compare("9 to 0", later9, there(first9, first))
  compare("and back to 9", again9, there(later9, first9))
}

/// What is allowed is there: the page works as before.
pub fn what_the_server_allows_is_sent_test() {
  use b <- bench.with(
    "refused",
    [
      #("lyn.json", "{}"),
      #(
        "ui/pages/index.lyngl",
        "pub fn Home(may: Bool = False) {\n let n = state(9)\n let a = prop(call(\"secret\", \"A\"))\n return <main><button onClick={fn() { n = 0 }}>{n}</button>{may && n < 5 ? a : \"\"}</main>\n}\n",
      ),
    ],
    fn(_) { functions() },
  )
  let has = fn(url) {
    string.contains(testing.body_str(testing.get(b.tc, url)), "SECRET-A.")
  }
  has("/?may=true") |> should.be_true
  has("/") |> should.be_false
}

/// A function of the file that asks for something else each time isn't asked again to find out what is sent.
pub fn it_is_worked_out_without_asking_again_test() {
  let assert Ok(file) =
    compiler.compile_source(
      "module app\nfn label(x) { return \"[\" + x + \"]\" }\nfn here() { return Page.path() }\nfn there() { return here() + \"!\" }\npub fn A() { let n = state(0) return <b onClick={fn() { n = 1 }}>{label(n)}{there()}</b> }\n",
      "a.lyngl",
    )
  let assert [found] = file.components
  found.loose |> should.equal(["here", "there"])
}
