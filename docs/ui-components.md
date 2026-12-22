# UI Components

`lyngl ui:add` copies a component into your project, where you change it as you like. The first one also writes `public/ui.css`.

```bash
lyngl ui:list
# Badge       A small label in one of four tones
# Card        A box with a title
# CrudPanel   Rows with a form to add and change them, kept in the page
# DataTable   Rows that can be searched, sorted, selected and paged
# Modal       A dialog over the page
# Pagination  Links to the pages of a list
# Progress    A bar for a job or an upload
# Toast       A note that any component can show
# VirtualList Ten thousand rows and more: only those in view are in the page
lyngl ui:add DataTable
```

The same is in [Studio](studio.md), in the UI Kit tab, with components of a GitHub repository. Add the stylesheet to your layout: `Page.head("<link rel=\"stylesheet\" href=\"/ui.css\">")`.

```text
import ui/components.{Badge, Card, CrudPanel, DataTable, Modal, Pagination, Progress, Toast, VirtualList}

<Card title="Orders">…</Card>
<Badge text="Paid" tone="good" />                      plain, good, warn, bad
<Progress percent={40} label="Importing" />
<DataTable rows={orders} columns={[{ key: "name", label: "Name" }, { key: "total", label: "Total" }]} perPage={25} />
<VirtualList rows={people} columns={[{ key: "name", label: "Name" }]} />
<Pagination page={page} pages={12} total={230} link="/posts?page=" />
<CrudPanel title="Teas" columns={[{ key: "name", label: "Name", required: true }]} rows={[{ id: 1, name: "Assam" }]} />
{open ? <Modal title="Delete?" onClose={() => open = false}>…</Modal> : null}
<Toast />
```

For a table of the database, `lyngl make:crud Tea` makes a page that lists, searches, adds, changes and deletes its rows.

## Sharing

```bash
lyngl ui:export ui/components/rating.lyngl --author "Zoë"   # ui/components/rating.lyn-ui.json
lyngl ui:install rating.lyn-ui.json                         # in another project
```

A component takes the module of the components folder (`ui/components`), and has to compile in the project before its file is written.
What it uses and the project doesn't have is named: install that first.

## Writing your own

```gleam
// ui/components/steps.lyngl
module ui/components

/// <Steps page={page} pages={12} onPick={n => page = n} />
pub fn Steps(page: Int, pages: Int, onPick: Event = null) {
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

import ui/components.{Steps}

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
      <Steps page={page} pages={12} onPick={pick} />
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
