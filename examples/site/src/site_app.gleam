//// Self-Contained Tea Shop Example Backend (`examples/site/src/site_app.gleam`).
//// Zero demo logic in `src/lyn/` — registered dynamically via `boot_module` in `lyn.json`.

import gleam/int
import gleam/list
import gleam/string
import lyn/admin
import lyn/json.{type JVal, JArr, JInt, JNull, JObj, JStr}
import lyn/ssr

pub type Product {
  Product(sku: String, name: String, price_cents: Int, about: String)
}

fn catalog() -> List(Product) {
  [
    Product(
      "green-tea",
      "Sencha green tea",
      950,
      "Grassy first-flush leaves from Uji.",
    ),
    Product(
      "oolong",
      "High-mountain oolong",
      1400,
      "Lightly oxidised, floral finish.",
    ),
    Product("kettle", "Gooseneck kettle", 4800, "Slow pour, 800 ml, steel."),
    Product("teapot", "Clay teapot", 3200, "Unglazed, holds 350 ml."),
  ]
}

fn format_cents(cents: Int) -> String {
  let dollars = cents / 100
  let rem = cents % 100
  let pad = case rem < 10 {
    True -> "0" <> int.to_string(rem)
    False -> int.to_string(rem)
  }
  "$" <> int.to_string(dollars) <> "." <> pad
}

fn product_to_jval(p: Product) -> JVal {
  JObj([
    #("sku", JStr(p.sku)),
    #("name", JStr(p.name)),
    #("priceCents", JInt(p.price_cents)),
    #("price", JStr(format_cents(p.price_cents))),
    #("about", JStr(p.about)),
  ])
}

/// Dynamic project boot entrypoint invoked by `lyn/project.load_project_boot`.
pub fn boot(_app_id: String, _project_dir: String) -> Nil {
  // The console: LYN_ADMIN_PASSWORD turns it on
  admin.group("Shop", "🍵", 1, "What the shop sells")
  admin.register(
    admin.AdminPanel(
      id: "catalog",
      group: "Shop",
      panel_type: "table",
      title: "Catalog",
      description: "Every product with its price",
      order: 1,
      columns: ["sku", "name", "price", "about"],
      permission: "",
      danger: False,
      confirm: "",
      handler: fn(_args, _req) {
        Ok(JObj([#("rows", JArr(list.map(catalog(), product_to_jval)))]))
      },
    ),
  )
  ssr.register_fn("site_catalog_list", fn(args) {
    let sort_by = case args {
      [a, ..] -> json.as_str(a)
      [] -> "name"
    }
    let q = case args {
      [_, b, ..] -> string.lowercase(string.trim(json.as_str(b)))
      _ -> ""
    }
    let filtered =
      catalog()
      |> list.filter(fn(p) {
        case q == "" {
          True -> True
          False ->
            string.contains(string.lowercase(p.name), q)
            || string.contains(string.lowercase(p.about), q)
            || string.contains(string.lowercase(p.sku), q)
        }
      })
    let sorted = case sort_by == "price" {
      True ->
        list.sort(filtered, fn(a, b) {
          int.compare(a.price_cents, b.price_cents)
        })
      False -> list.sort(filtered, fn(a, b) { string.compare(a.name, b.name) })
    }
    JArr(list.map(sorted, product_to_jval))
  })

  ssr.register_fn("site_find_product", fn(args) {
    let sku = case args {
      [a, ..] -> json.as_str(a)
      [] -> ""
    }
    case list.find(catalog(), fn(p) { p.sku == sku }) {
      Ok(p) -> product_to_jval(p)
      Error(_) -> JNull
    }
  })

  ssr.register_fn("site_money", fn(args) {
    let cents = case args {
      [a, ..] -> json.as_int(a, 0)
      [] -> 0
    }
    JStr(format_cents(cents))
  })
}
