//// Real `.lyngl` Compiler, VLQ v3 Source Maps, Tree-Shaking, SSR Permission Stripping,
//// Inline `@Server` RPC, and Real Node.js `BrowserSession` Hydration & Reactivity Tests.

import gleam/list
import gleam/string
import gleeunit/should
import lyn/app
import lyn/auth
import lyn/compiler
import lyn/crypto
import lyn/ffi
import lyn/json.{JInt, JObj, JStr}
import lyn/permissions
import lyn/runtime
import lyn/ssr
import lyn/testing

pub fn static_component_ships_zero_bytes_js_test() {
  let src =
    "pub fn StaticAbout() {\n"
    <> "  Page.title(\"About\")\n"
    <> "  return (<section><h1>Static</h1><p>Zero JS</p></section>)\n"
    <> "}\n"
  let assert Ok(cf) = compiler.compile_source(src, "about.lyngl")
  let assert [comp] = cf.components
  should.be_false(comp.is_interactive)
  comp.minified_js
  |> should.equal("")
  comp.mode
  |> should.equal(ssr.Static)
}

pub fn interactive_component_sourcemap_and_stdlib_treeshake_test() {
  let src =
    "pub fn Counter() {\n"
    <> "  let count = state(0)\n"
    <> "  return (\n"
    <> "    <div>\n"
    <> "      <span class=\"val\">{count}</span>\n"
    <> "      <button id=\"inc\" onClick={() => count = count + 1}>+</button>\n"
    <> "    </div>\n"
    <> "  )\n"
    <> "}\n"
  let assert Ok(cf) = compiler.compile_source(src, "counter.lyngl")
  let assert [comp] = cf.components
  should.be_true(comp.is_interactive)
  should.be_true(string.contains(
    comp.minified_js,
    "window.__lyn.register(\"Counter\"",
  ))
  should.be_ok(testing.node_check_js(comp.minified_js))

  // VLQ v3 Source Map valid JSON
  let assert Ok(smap) = json.parse(comp.source_map)
  json.get_int(smap, "version", 0)
  |> should.equal(3)

  // Stdlib tree-shaker (`gleam.json`) only includes helpers actually called
  let shaken = runtime.tree_shake_stdlib("const x = __pe.gleam.first(arr);")
  should.be_true(string.contains(shaken, "first:"))
  should.be_false(string.contains(shaken, "swFormat"))
}

pub fn ssr_permission_stripping_test() {
  permissions.reset()
  permissions.define_role("admin", ["*"])
  permissions.define_role("viewer", ["board.view"])
  permissions.configure_role_resolver(fn(u) { [json.get_str(u, "role", "")] })

  let src =
    "pub fn PermBox() {\n"
    <> "  return (\n"
    <> "    <div>\n"
    <> "      <p>Public</p>\n"
    <> "      <button permission=\"admin.nuke\">Nuke</button>\n"
    <> "    </div>\n"
    <> "  )\n"
    <> "}\n"
  let assert Ok(cf) = compiler.compile_source(src, "perm.lyngl")
  let assert [comp] = cf.components

  // Viewer does NOT see the permission-gated button in SSR HTML
  auth.set_user(JObj([#("id", JInt(2)), #("role", JStr("viewer"))]))
  let #(sig_v, _) =
    compiler.render_compiled_component(
      comp,
      [],
      runtime.ctx_new("PermBox", "c1"),
    )
  let assert runtime.RenderOk(html_v) = sig_v
  should.be_true(string.contains(html_v, "Public"))
  should.be_false(string.contains(html_v, "Nuke"))

  // Admin DOES see it
  auth.set_user(JObj([#("id", JInt(1)), #("role", JStr("admin"))]))
  let #(sig_a, _) =
    compiler.render_compiled_component(
      comp,
      [],
      runtime.ctx_new("PermBox", "c2"),
    )
  let assert runtime.RenderOk(html_a) = sig_a
  should.be_true(string.contains(html_a, "Nuke"))
}

pub fn browser_session_hydrates_compiled_lyngl_and_server_rpc_test() {
  let tmp = "/tmp/lyn-gleam-bs-" <> crypto.random_hex(4)
  let _ = ffi.mkdir_p(tmp <> "/ui/pages")
  let _ =
    ffi.write_file_utf8(
      tmp <> "/lyn.json",
      "{\"sources\":[\"ui/pages\"],\"pages\":\"ui/pages\",\"public\":\"public\",\"cache\":\".lyn-cache\",\"navigation\":\"spa\"}",
    )
  let _ =
    ffi.write_file_utf8(
      tmp <> "/ui/pages/index.lyngl",
      "// @Server\n"
        <> "pub fn double_it(n: Int) {\n"
        <> "  return n * 2\n"
        <> "}\n\n"
        <> "pub fn CounterPage() {\n"
        <> "  let count = state(1)\n"
        <> "  fn doDouble() {\n"
        <> "    count = double_it(count);\n"
        <> "  }\n"
        <> "  return (\n"
        <> "    <main>\n"
        <> "      <span id=\"out\">{count}</span>\n"
        <> "      <button id=\"inc\" onClick={() => count = count + 1}>+1</button>\n"
        <> "      <button id=\"dbl\" onClick={doDouble}>x2</button>\n"
        <> "    </main>\n"
        <> "  )\n"
        <> "}\n",
    )

  let aid = app.create(tmp)
  should.be_ok(app.boot(aid))
  let tc = testing.client(aid)

  // Verify inline @Server RPC executes natively in BEAM!
  let rpc_res = testing.rpc(tc, "double_it", [JInt(7)])
  rpc_res.status
  |> should.equal(200)
  json.get_int(testing.body_json(rpc_res), "result", 0)
  |> should.equal(14)

  // Render full SSR document & hydrate in real Node.js BrowserSession!
  let page_res = testing.get(tc, "/")
  page_res.status
  |> should.equal(200)
  should.be_true(string.contains(
    testing.body_str(page_res),
    "data-pe-comp=\"CounterPage\"",
  ))

  let assert Ok(bs) =
    testing.browser_eval(
      [#("/", page_res)],
      "/",
      [#("double_it", JInt(4))],
      "const out = b.document.getElementById('out');\n"
        <> "const init = out.textContent;\n"
        <> "b.document.getElementById('inc').dispatchEvent({ type: 'click' });\n"
        <> "await settle(10);\n"
        <> "const afterInc = b.document.getElementById('out').textContent;\n"
        <> "b.document.getElementById('dbl').dispatchEvent({ type: 'click' });\n"
        <> "await settle(20);\n"
        <> "const afterDbl = b.document.getElementById('out').textContent;\n"
        <> "return { init, afterInc, afterDbl };",
    )
  let r = json.get(bs, "result")
  json.get_str(r, "init", "")
  |> should.equal("1")
  json.get_str(r, "afterInc", "")
  |> should.equal("2")
  json.get_str(r, "afterDbl", "")
  |> should.equal("4")
  let assert json.JArr(errs) = json.get(bs, "errors")
  list.length(errs)
  |> should.equal(0)

  ffi.rm_rf(tmp)
}

pub fn spaces_within_a_line_are_kept_test() {
  let src =
    "pub fn Name(a: String = \"Ann\", b: String = \"Lee\") {\n  return <p>\n    {a} {b} <b>x</b> <i>y</i>\n    <u>z</u>\n  </p>\n}\n"
  let assert Ok(cf) = compiler.compile_source(src, "spaces.lyngl")
  let assert [comp] = cf.components
  let assert #(runtime.RenderOk(html), _) =
    compiler.render_compiled_component(comp, [], runtime.ctx_new("Name", "c3"))
  html
  |> string.contains("Ann Lee <b>x</b> <i>y</i><u>z</u></p>")
  |> should.be_true
}

/// The root of a component is found in the markup, whatever that holds and however long it is.
pub fn mark_of_the_root_element_test() {
  let render = fn(html) {
    runtime.component_register(runtime.ComponentEntry(
      name: "RootMark",
      renderer: fn(_, ctx) { #(runtime.RenderOk(html), ctx) },
      minified_js: "",
      debug_js: "",
      debug_nested_js: "",
      source_map: "",
      is_interactive: True,
      source_file: "",
      nested: fn(_, ctx) { #(runtime.RenderOk(html), ctx) },
      nested_js: "",
      parts: [],
      has_state: False,
    ))
    let assert runtime.RenderOk(out) = runtime.render_component("RootMark", [])
    out
  }
  let wrapped = fn(html) {
    string.starts_with(
      render(html),
      "<div style=\"display:contents\" data-pe-id=",
    )
  }
  let itself = fn(html, tag) {
    string.starts_with(render(html), "<" <> tag <> " data-pe-id=")
  }

  should.be_true(itself("<p>one</p>", "p"))
  should.be_true(itself(" <ul><li>1</li><li>2<br>3</li></ul>\n", "ul"))
  should.be_true(itself("<input name=\"a\">", "input"))
  should.be_true(itself("<img src=\"a.png\" />", "img"))
  should.be_true(itself("<p><!-- </p> < > --><b>é</b></p>", "p"))
  should.be_true(wrapped("<p>one</p><p>two</p>"))
  should.be_true(wrapped("<p>one</p> and text"))
  should.be_true(wrapped("<br><p>one</p>"))
  should.be_true(wrapped("text"))
  should.be_true(wrapped("<p>never closed"))
  should.be_true(wrapped("<p><!-- never closed</p>"))

  // 600 KB of markup. Counting from the start at each tag took minutes.
  let rows =
    string.repeat("<tr><td>añb</td><td class=\"x\">1</td></tr>", 15_000)
  let t0 = ffi.now_ms()
  should.be_true(itself("<table>" <> rows <> "</table>", "table"))
  should.be_true(ffi.now_ms() - t0 < 5000)
}
