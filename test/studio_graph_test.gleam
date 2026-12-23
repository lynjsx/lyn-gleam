//// Studio's component graph: props, what renders what, pages and layouts, and who
//// reads or writes each context, from the parser's reading of the files.

import gleam/list
import gleam/string
import gleeunit/should
import lyn/app
import lyn/crypto
import lyn/ffi
import lyn/graph
import lyn/json.{type JVal, JArr, JBool, JInt, JNull, JStr}
import lyn/project
import lyn/testing

fn write(dir: String, file: String, text: String) -> Nil {
  let path = dir <> "/" <> file
  let parts = string.split(path, "/")
  let folder = string.join(list.take(parts, list.length(parts) - 1), "/")
  let assert Ok(_) = ffi.mkdir_p(folder)
  let assert Ok(_) = ffi.write_file_utf8(path, text)
  Nil
}

fn find(items: JVal, key: String, value: String) -> JVal {
  let assert Ok(found) =
    list.find(json.as_list(items), fn(i) { json.get_str(i, key, "") == value })
  found
}

fn strs(items: List(String)) -> JVal {
  JArr(list.map(items, JStr))
}

pub fn component_graph_test() {
  let dir =
    ffi.temporary_folder() <> "/lyn-gleam-graph-" <> crypto.random_hex(4)
  write(
    dir,
    "ui/pages/layout.lyngl",
    "module shop/pages

pub fn ShopLayout(children: String = \"\") {
  let cart = context(\"cart\", [])
  return <div><b>{cart.length}</b>{children}</div>
}
",
  )
  write(
    dir,
    "ui/pages/admin/layout.lyngl",
    "module shop/pages

pub fn AdminLayout(children: String = \"\") {
  return <section>{children}</section>
}
",
  )
  write(
    dir,
    "ui/pages/admin/index.lyngl",
    "module shop/pages

import shop/components.{Badge}

pub fn AdminHome() {
  context_set(\"title\", \"Admin\")
  return <Badge label=\"admin\" />
}
",
  )
  write(
    dir,
    "ui/pages/index.lyngl",
    "module shop/pages

import shop/components.{AddToCart, Card}

/// @Route(\"/shop\")
pub fn Shop(sort: String = \"name\") {
  let items = [\"a\", \"b\"]
  return (
    <main>
      <Card title=\"Teas\">
        {items.map(i => <AddToCart sku={i} />)}
      </Card>
      <Missing />
    </main>
  )
}
",
  )
  write(
    dir,
    "ui/components/parts.lyngl",
    "module shop/components

pub fn Card(title: String, count: Int = 0, children: String = \"\") {
  return <div class=\"card\"><h2>{title}</h2>{children}</div>
}

pub fn AddToCart(sku: String) {
  let cart = context(\"cart\", [])
  return <button onClick={() => cart = [...cart, sku]}>Add</button>
}

pub fn Badge(label) {
  let title = context(\"title\", \"Shop\")
  return <span>{title}: {label}</span>
}
",
  )
  write(
    dir,
    "ui/components/broken.lyngl",
    "module shop/components

pub fn Broken( {
",
  )
  write(
    dir,
    "src/shop.gleam",
    "import lyn/json
import lyn/runtime

pub fn before() {
  runtime.context_set(\"title\", json.JStr(\"Hello\"))
}
",
  )

  let g = graph.graph(project.load_config(dir))
  let comps = json.get(g, "components")

  // sorted by file, then line; the broken file draws nothing but the rest is there
  json.as_list(comps)
  |> list.map(json.get_str(_, "id", ""))
  |> should.equal([
    "shop/components.Card", "shop/components.AddToCart", "shop/components.Badge",
    "shop/pages.AdminHome", "shop/pages.AdminLayout", "shop/pages.Shop",
    "shop/pages.ShopLayout",
  ])
  let assert [problem] = json.get_arr(g, "problems")
  json.get_str(problem, "file", "")
  |> should.equal("ui/components/broken.lyngl")
  json.get_int(problem, "line", 0) |> should.equal(3)

  // props: types and defaults as written
  let card = find(comps, "id", "shop/components.Card")
  json.get_str(card, "file", "") |> should.equal("ui/components/parts.lyngl")
  json.get(card, "line") |> should.equal(JInt(3))
  json.get_str(card, "kind", "") |> should.equal("component")
  json.get_str(card, "name", "") |> should.equal("Card")
  let props = json.get(card, "props")
  let title = find(props, "name", "title")
  json.get(title, "type") |> should.equal(JStr("String"))
  json.get(title, "required") |> should.equal(JBool(True))
  json.get(title, "default") |> should.equal(JNull)
  let count = find(props, "name", "count")
  json.get(count, "type") |> should.equal(JStr("Int"))
  json.get(count, "required") |> should.equal(JBool(False))
  json.get(count, "default") |> should.equal(JStr("0"))
  json.get(find(props, "name", "children"), "default")
  |> should.equal(JStr("\"\""))
  json.as_list(props)
  |> list.map(json.get_str(_, "name", ""))
  |> should.equal(["title", "count", "children"])
  json.get(
    find(
      json.get(find(comps, "id", "shop/components.Badge"), "props"),
      "name",
      "label",
    ),
    "type",
  )
  |> should.equal(JStr(""))

  // a page with its route and layouts, and what it renders (the tag inside an expression too)
  let shop = find(comps, "id", "shop/pages.Shop")
  json.get(shop, "kind") |> should.equal(JStr("page"))
  json.get(shop, "route") |> should.equal(JStr("/shop"))
  json.get(shop, "layouts") |> should.equal(strs(["shop/pages.ShopLayout"]))
  let assert [r_card, r_add, r_missing] = json.get_arr(shop, "renders")
  json.get(r_card, "component") |> should.equal(JStr("shop/components.Card"))
  json.get(r_card, "tag") |> should.equal(JStr("Card"))
  json.get(r_card, "props") |> should.equal(strs(["title", "children"]))
  json.get(r_card, "line") |> should.equal(JInt(10))
  json.get(r_add, "component")
  |> should.equal(JStr("shop/components.AddToCart"))
  json.get(r_add, "props") |> should.equal(strs(["sku"]))
  json.get(r_add, "line") |> should.equal(JInt(11))
  json.get(r_missing, "component") |> should.equal(JNull)
  json.get(r_missing, "tag") |> should.equal(JStr("Missing"))

  // layouts: the root one outermost, then the folder's
  let admin = find(comps, "id", "shop/pages.AdminHome")
  json.get(admin, "route") |> should.equal(JStr("/admin"))
  json.get(admin, "layouts")
  |> should.equal(strs(["shop/pages.ShopLayout", "shop/pages.AdminLayout"]))
  json.get(find(comps, "id", "shop/pages.AdminLayout"), "kind")
  |> should.equal(JStr("layout"))
  json.get(find(comps, "id", "shop/pages.ShopLayout"), "kind")
  |> should.equal(JStr("layout"))
  json.get(find(comps, "id", "shop/pages.ShopLayout"), "route")
  |> should.equal(JNull)

  // contexts: a handler that assigns writes, the others read
  let add_ctx =
    find(
      json.get(find(comps, "id", "shop/components.AddToCart"), "contexts"),
      "id",
      "client:cart",
    )
  json.get(add_ctx, "access") |> should.equal(JStr("write"))
  json.get(add_ctx, "kind") |> should.equal(JStr("client"))
  json.get(add_ctx, "variable") |> should.equal(JStr("cart"))
  json.get(
    find(
      json.get(find(comps, "id", "shop/pages.ShopLayout"), "contexts"),
      "id",
      "client:cart",
    ),
    "access",
  )
  |> should.equal(JStr("read"))
  json.get(find(json.get(admin, "contexts"), "id", "client:title"), "access")
  |> should.equal(JStr("write"))

  let contexts = json.get(g, "contexts")
  json.as_list(contexts)
  |> list.map(json.get_str(_, "id", ""))
  |> should.equal(["client:cart", "client:title"])
  let cart = find(contexts, "id", "client:cart")
  json.get(cart, "key") |> should.equal(JStr("cart"))
  json.get(cart, "default") |> should.equal(JStr("[]"))
  json.get(cart, "readers") |> should.equal(strs(["shop/pages.ShopLayout"]))
  json.get(cart, "writers") |> should.equal(strs(["shop/components.AddToCart"]))
  // context_set while the server renders, in a page and in the app's Gleam code
  let title_ctx = find(contexts, "id", "client:title")
  json.get(title_ctx, "default") |> should.equal(JStr("\"Shop\""))
  json.get(title_ctx, "readers")
  |> should.equal(strs(["shop/components.Badge"]))
  json.get(title_ctx, "writers")
  |> should.equal(strs(["shop/pages.AdminHome", "src/shop.gleam"]))
  ffi.rm_rf(dir)
}

pub fn studio_has_the_components_tab_test() {
  let aid = app.create(ffi.cwd() <> "/examples/site")
  should.be_ok(app.enable_studio(aid))
  should.be_ok(app.boot(aid))
  let tc = testing.client(aid)
  let page = testing.get(tc, "/_lyn/studio")
  page.status |> should.equal(200)
  let body = testing.body_str(page)
  string.contains(body, "data-tab=\"graph\"") |> should.be_true
  let assert Ok(view) =
    ffi.read_file_utf8(ffi.cwd() <> "/priv/ui/studio-graph.js")
  string.contains(body, "<script>\n" <> view <> "</script>") |> should.be_true
  string.contains(body, "__STUDIO_GRAPH_JS__") |> should.be_false
  // characters beyond ASCII arrive whole (UTF-8), in the page and in the view
  string.contains(body, "<title>Lyn Studio — Developer Management UI</title>")
  |> should.be_true
  string.contains(body, "← All Requests") |> should.be_true
  string.contains(body, "Reading the project…") |> should.be_true
  string.contains(body, "\u{FFFD}") |> should.be_false
  let res = testing.get(tc, "/_lyn/studio/api/graph")
  res.status |> should.equal(200)
  let g = testing.body_json(res)
  let product = find(json.get(g, "components"), "id", "site/pages.SiteProduct")
  json.get(product, "route") |> should.equal(JStr("/products/{sku}"))
  json.get(product, "layouts") |> should.equal(strs(["site/pages.SiteLayout"]))
  json.get(find(json.get(g, "contexts"), "id", "client:cart"), "writers")
  |> should.equal(strs(["site/pages.SiteProduct"]))
  // not for another computer
  testing.get(
    testing.with_remote_addr(tc, "10.0.0.5"),
    "/_lyn/studio/api/graph",
  ).status
  |> should.equal(403)
}
