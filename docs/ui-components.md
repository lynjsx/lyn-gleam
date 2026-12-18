# UI Components

`lyngl ui:add` copies a component into your project, where you change it as you like. The first one also writes `public/ui.css`.

```bash
lyngl ui:list
# Badge       A small label in one of four tones
# Card        A box with a title
# DataTable   Rows that can be searched and sorted
# Modal       A dialog over the page
# Progress    A bar for a job or an upload
# Toast       A note that any component can show
lyngl ui:add DataTable
```

Add the stylesheet to your layout: `Page.head("<link rel=\"stylesheet\" href=\"/ui.css\">")`.

```text
import ui/components.{Badge, Card, DataTable, Modal, Progress, Toast}

<Card title="Orders">…</Card>
<Badge text="Paid" tone="good" />                      plain, good, warn, bad
<Progress percent={40} label="Importing" />
<DataTable rows={orders} columns={[{ key: "name", label: "Name" }, { key: "total", label: "Total" }]} />
{open ? <Modal title="Delete?" onClose={() => open = false}>…</Modal> : null}
<Toast />
```

## Writing your own

```gleam
// ui/components/pagination.lyngl
module ui/components

/// <Pagination page={page} pages={12} onPick={n => page = n} />
pub fn Pagination(page: Int, pages: Int, onPick: Event = null) {
  return (
    <nav class="ui-pages" aria-label="Pages">
      <button type="button" disabled={page <= 1} onClick={() => onPick(page - 1)}>Back</button>
      <span>{page} of {pages}</span>
      <button type="button" disabled={page >= pages} onClick={() => onPick(page + 1)}>Next</button>
    </nav>
  )
}
```

```gleam
// ui/pages/orders.lyngl
module shop/pages

import ui/components.{Pagination}

/// @Server
pub fn orders_page(page: Int) {
  return call("orders_page", page)
}

pub fn Orders() {
  let page = state(1)
  let rows = state(call("orders_page", 1))

  fn pick(n) {
    rows = orders_page(n);
    page = n;
  }

  return (
    <main>
      <ul>{rows.map(r => <li key={r.id}>{r.name}</li>)}</ul>
      <Pagination page={page} pages={12} onPick={pick} />
    </main>
  )
}
```

```gleam
// src/orders.gleam
import gleam/result
import lyn/db
import lyn/json.{JArr, JInt}
import lyn/ssr

pub fn register() -> Nil {
  ssr.register_fn("orders_page", fn(args) {
    let page = case args {
      [n, ..] -> json.as_int(n, 1)
      [] -> 1
    }
    db.query("SELECT id, name FROM orders ORDER BY id LIMIT 20 OFFSET ?", [
      JInt({ page - 1 } * 20),
    ])
    |> result.unwrap([])
    |> JArr
  })
}
```

A parameter of the type `Event` is a function of the parent.
