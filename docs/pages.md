# Pages, Layouts and Navigation

## Files are URLs

| File in `ui/pages` | URL |
| --- | --- |
| `index.lyngl` | `/` |
| `about.lyngl` | `/about` |
| `blog/index.lyngl` | `/blog` |
| `blog/[slug].lyngl` | `/blog/hello`, with `slug` |
| `files/[...path].lyngl` | `/files/a/b/c`, with `path` |
| `layout.lyngl` | no URL: around every page of its folder and those below |
| `not_found.lyngl` | shown for what isn't there |
| `_draft.lyngl` | no URL |

Each address has one page. Two files for the same one (`about.lyngl` and `about/index.lyngl`, `[id].lyngl` and `[slug].lyngl`), two
layouts or two pages for what isn't there in one folder are an error that names both files.

The page is the first component of the file. `@Route` gives it another address:

```gleam
// ui/pages/product.lyngl
module shop/pages

/// @Route("/products/{id}")
pub fn Product(id: Int, tab: String = "about") {
  let found = call("product", id)
  if is_null(found) {
    Page.not_found("There is no product " + id)
  }
  Page.title(found.name)

  return (
    <article>
      <h1>{found.name}</h1>
      <p>Tab: {tab}</p>
    </article>
  )
}
```

```gleam
// src/products.gleam
import lyn/db
import lyn/json.{JNull}
import lyn/ssr

pub fn register() -> Nil {
  ssr.register_fn("product", fn(args) {
    case db.first("SELECT id, name FROM products WHERE id = ?", args) {
      Ok(row) -> row
      Error(_) -> JNull
    }
  })
}
```

- `{id}` is the parameter `id`. It is an `Int`, so `/products/x` is a 404.
- Other parameters come from the query: `/products/7?tab=price`.

## What a page says about itself

```gleam
// ui/pages/old.lyngl
module shop/pages

pub fn Old(to: String = "") {
  Page.title("Moved")
  Page.head("<meta name=\"robots\" content=\"noindex\">")
  if to == "shop" {
    Page.redirect("/products/7", 301)
  }
  return <p>You asked for {Page.path()}</p>
}
```

A condition on `Page.path()` in the markup is decided in the browser, which follows links, so what it chooses from is in the source of every page:
`{Page.path() == "/staff" ? phone : ""}` sends `phone` everywhere. To give it to that page only, ask for the address where the value is made:
`let phone = Page.path() == "/staff" ? call("staff_phone") : ""` (inside `prop(…)` if the component has state), and show `{phone}`.

`Page.redirect` without a number is a 302. The text of `Page.head` goes into the page as it is: never put a visitor's text in it.

## Layouts

```gleam
// ui/pages/layout.lyngl
module shop/pages

import shop/components.{Cart}

pub fn ShopLayout(children: String = "") {
  Page.title("Shop")
  Page.head("<link rel=\"stylesheet\" href=\"/app.css\">")

  return (
    <div class="site">
      <nav><a href="/">Home</a> <Cart /></nav>
      <main>{children}</main>
    </div>
  )
}
```

```gleam
// ui/components/cart.lyngl
module shop/components

pub fn Cart() {
  let cart = context("cart", [])
  return <b>{cart.length} in the cart</b>
}
```

A layout in `ui/pages/admin/` goes inside this one, around the pages of that folder. A page's title wins over the layout's. Guards belong on
pages: on a layout they are an error.

## Not found

```gleam
// ui/pages/not_found.lyngl
module shop/pages

pub fn Missing() {
  Page.title("Not found")
  return <p>Nothing at {Page.path()}. <a href="/">Back to the shop</a></p>
}
```

## Navigation

With `"navigation": "spa"` in `lyn.json`, a click on a link loads the next page and swaps it in. The layout's state and `context()` stay. The
address, the back button and the scroll position work as usual.

```gleam
// ui/pages/go.lyngl
module shop/pages

pub fn Go() {
  return (
    <p>
      <a href="/products/7">Swaps the page in</a>
      <a href="/products/7" data-reload>Loads it in full</a>
      <button onClick={() => navigate("/products/7")}>From a handler</button>
      <button onClick={() => navigate("/", { reload: true })}>In full: after signing in or out</button>
      <button onClick={() => navigate("?tab=price", { shallow: true, replace: true })}>Only the address</button>
    </p>
  )
}
```

## Static files

`public/logo.svg` is `/logo.svg`. Files that start with a dot, and links that lead out of `public`, aren't served.
