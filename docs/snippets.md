# Snippets

Short recipes to copy. Each is a page you can put in `ui/pages/` and open.

## Counter

```gleam
// ui/pages/counter.lyngl
module recipes/pages

pub fn Counter() {
  let count = state(0)
  return (
    <main>
      <button onClick={fn() { count = count - 1 }}>−</button>
      <b>{count}</b>
      <button onClick={fn() { count = count + 1 }}>+</button>
    </main>
  )
}
```

## Form with errors per field

```gleam
// ui/pages/contact.lyngl
module recipes/pages

/// @Server
/// @RateLimit(5, 60)
pub fn send_message(email: String, text: String) {
  let errors = {}
  if !email.includes("@") { errors = { ...errors, email: "Please write your email address" } }
  if text.trim().length < 10 { errors = { ...errors, text: "At least 10 characters" } }
  return { ok: Object.keys(errors).length == 0, errors: errors }
}

pub fn Contact() {
  let email = state("")
  let text = state("")
  let errors = state(empty_obj())
  let done = state(false)

  fn send(e) {
    e.preventDefault();
    const answer = send_message(email, text);
    errors = answer.errors;
    done = answer.ok;
  }

  if done {
    return <p>Thank you</p>
  }

  return (
    <form onSubmit={send}>
      <input value={email} onInput={fn(e) { email = e.target.value }} placeholder="Email" />
      <small class="error">{errors.email}</small>
      <textarea value={text} onInput={fn(e) { text = e.target.value }}></textarea>
      <small class="error">{errors.text}</small>
      <button>Send</button>
    </form>
  )
}
```

With the database, the function is a Gleam one: see [Server functions in Gleam](components.md#server-functions-in-gleam).

## Filter a list while typing

```gleam
// ui/pages/teas.lyngl
module recipes/pages

pub fn Teas() {
  let query = state("")
  let teas = ["Assam", "Darjeeling", "Earl Grey", "Sencha"]
  let found = teas.filter(t => lower(t).includes(lower(query)))

  return (
    <main>
      <input type="search" value={query} onInput={fn(e) { query = e.target.value }} placeholder="Filter" />
      <ul>{found.map(t => <li key={t}>{t}</li>)}</ul>
      {found.length == 0 ? <p>Nothing found</p> : null}
    </main>
  )
}
```

## Search on the server, after a pause

```gleam
// ui/pages/find.lyngl
module recipes/pages

/// @Server
pub fn find_cities(q: String) {
  return ["Berlin", "Bern", "Lima", "Lisbon", "London"].filter(c => lower(c).startsWith(lower(q)))
}

pub fn Find() {
  let q = state("")
  let cities = state([])

  fn search(text) {
    const found = find_cities(text);
    if (text == q) cities = found;
  }

  fn typed(e) {
    q = e.target.value;
    clearTimeout(window.findTimer);
    window.findTimer = setTimeout(() => search(q), 300);
  }

  return (
    <main>
      <input value={q} onInput={typed} />
      <ul>{cities.map(c => <li key={c}>{c}</li>)}</ul>
    </main>
  )
}
```

`if (text == q)` drops the answer to an older search that arrives late.

## Dialog

```gleam
// ui/pages/remove.lyngl
module recipes/pages

pub fn Remove() {
  let open = state(false)
  let removed = state(false)

  return (
    <main>
      <button onClick={fn() { open = true }}>Delete account</button>
      {open ? (
        <div class="overlay" onClick={fn() { open = false }}>
          <div role="dialog" aria-modal="true" onClick={fn(e) { e.stopPropagation() }}>
            <p>Are you sure?</p>
            <button onClick={() => { removed = true; open = false; }}>Delete</button>
            <button onClick={fn() { open = false }}>Cancel</button>
          </div>
        </div>
      ) : null}
      <p>{removed ? "Deleted" : ""}</p>
    </main>
  )
}
```

For a plain question, `if (confirm("Are you sure?")) { … }` in a handler is enough. `lyngl ui:add Modal` copies a ready dialog.

## Tabs that stay in the URL

```gleam
// ui/pages/info.lyngl
module recipes/pages

pub fn Info(tab: String = "about") {
  let current = state(tab)

  fn show(name) {
    current = name;
    navigate("?tab=" + name, { shallow: true, replace: true });
  }

  return (
    <main>
      <nav>
        {["about", "price", "reviews"].map(t => (
          <button key={t} class={t == current ? "on" : ""} onClick={() => show(t)}>{t}</button>
        ))}
      </nav>
      {case current {
        "price" -> <section>Prices</section>
        "reviews" -> <section>Reviews</section>
        _ -> <section>About us</section>
      }}
    </main>
  )
}
```

## Remember a choice in the browser

```gleam
// ui/pages/theme.lyngl
module recipes/pages

pub fn Theme() {
  let theme = state("light")

  fn start() {
    theme = localStorage.getItem("theme") || "light";
  }

  fn turn() {
    theme = theme == "light" ? "dark" : "light";
    localStorage.setItem("theme", theme);
  }

  return (
    <div class={"page " + theme} onMount={start}>
      <button onClick={turn}>{theme == "light" ? "Dark" : "Light"}</button>
    </div>
  )
}
```

## More rows on demand

```gleam
// ui/pages/log.lyngl
module recipes/pages

/// @Server
pub fn log_rows(after: Int) {
  let rows = []
  for (const i of [1, 2, 3, 4, 5]) {
    if (after + i <= 12) rows = [...rows, { id: after + i, text: "Entry " + (after + i) }];
  }
  return rows
}

pub fn Log() {
  let rows = state([])
  let more = state(true)

  fn load() {
    const next = log_rows(rows.length == 0 ? 0 : rows[rows.length - 1].id);
    rows = [...rows, ...next];
    more = next.length == 5;
  }

  return (
    <main onMount={load}>
      <ul>{rows.map(r => <li key={r.id}>{r.text}</li>)}</ul>
      <button hidden={!more} onClick={load}>More</button>
    </main>
  )
}
```

## Keyboard shortcut

```gleam
// ui/pages/keys.lyngl
module recipes/pages

pub fn Keys() {
  let hits = state(0)

  fn listen() {
    const press = (e) => { if (e.key == "/") hits = hits + 1; };
    document.addEventListener("keydown", press);
    return () => document.removeEventListener("keydown", press);
  }

  return <main onMount={listen}><p>Pressed: <b>{hits}</b></p></main>
}
```

What `onMount` returns runs when the element leaves the page.

## A function for some users only

```gleam
// ui/pages/articles.lyngl
module recipes/pages

/// @Server
/// @Auth
/// @Permission("articles.publish")
/// @RateLimit(20, 60)
pub fn publish_article(id: Int) {
  return call("articles_publish", id)
}

pub fn Articles() {
  let message = state("")

  fn publish() {
    try {
      publish_article(1);
      message = "Published";
    } catch (err) {
      message = err.status == 401 ? "Please sign in" : err.message;
    }
  }

  return (
    <main>
      <button permission="articles.publish" onClick={publish}>Publish</button>
      <p>{message}</p>
    </main>
  )
}
```

```gleam
// src/articles.gleam
import lyn/db
import lyn/json.{JBool}
import lyn/ssr

pub fn register() -> Nil {
  ssr.register_fn("articles_publish", fn(args) {
    case db.execute("UPDATE articles SET live = 1 WHERE id = ?", args) {
      Ok(#(changed, _)) -> JBool(changed == 1)
      Error(_) -> JBool(False)
    }
  })
}
```

## JSON endpoint and CSV download

```gleam
// src/sales.gleam
import gleam/string
import lyn/app
import lyn/http
import lyn/json.{JArr, JInt, JObj, JStr}
import lyn/rpc
import lyn/validation

pub fn register(app_id: String) -> Nil {
  let open = rpc.empty_attrs()
  app.add_endpoint(app_id, "GET", "/api/sales", "sales", open, [], fn(_req, _params) {
    let may = JObj([#("month", JStr("May")), #("total", JInt(120))])
    http.response_json(JObj([#("rows", JArr([may]))]), 200)
  })
  app.add_endpoint(app_id, "GET", "/sales.csv", "sales_csv", open, [], fn(_req, _params) {
    [["month", "total"], ["May", "120"]]
    |> list_to_csv
    |> http.response_text(200)
    |> http.set_header("Content-Type", "text/csv; charset=utf-8")
    |> http.set_header("Content-Disposition", "attachment; filename=\"sales.csv\"")
  })
}

fn list_to_csv(rows: List(List(String))) -> String {
  case rows {
    [] -> ""
    [row, ..rest] ->
      string.append(validation.csv_row(row) <> "\r\n", list_to_csv(rest))
  }
}
```

## Elsewhere in the guides

- [Sign-in page](auth-and-middleware.md#signing-in)
- [Upload](uploads-and-storage.md)
- [List that updates for everyone](live.md)
- [Background job with a progress bar](queue-and-schedule.md#background-jobs)
- [Drag and drop](components.md#drag-and-drop)
- [Logging requests](auth-and-middleware.md#middleware)
