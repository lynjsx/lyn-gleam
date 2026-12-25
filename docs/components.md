# Components

A component is a function whose name starts with a capital. It lives in a `.lyngl` file (or `.lgleam`, which is [the same](project-structure.md#file-extensions)) and returns markup.

```gleam
// ui/components/price.lyngl
module shop/components

/// <Price cents={450} />
pub fn Price(cents: Int, currency: String = "$") {
  return <span class="price">{currency}{(cents / 100).toFixed(2)}</span>
}
```

```gleam
// ui/pages/index.lyngl
module shop/pages

import shop/components.{Price, Panel, Stepper}

pub fn Shop() {
  return (
    <Panel title="Teas">
      <p>Sencha <Price cents={950} /></p>
      <Stepper label="Cups" />
    </Panel>
  )
}
```

`module` gives the file a namespace, and `import` names the components it uses from others. Component names are unique in an app.

## Markup

```gleam
// ui/components/markup.lyngl
module shop/components

pub fn Markup(name: String = "Ann", admin: Bool = False) {
  let teas = [{ id: 1, name: "Assam" }, { id: 2, name: "Sencha" }]

  return (
    <>
      <p>Hello, {name}. 2 + 3 is {2 + 3}.</p>
      <p class={admin ? "admin" : ""} style={{ color: "teal", marginTop: "4px" }}>Text from users is escaped: {"<b>"}</p>
      <ul data-kind="list">{teas.map(t => <li key={t.id}>{t.name}</li>)}</ul>
      {admin && <a href="/admin">Admin</a>}
      {teas.length == 0 ? <p>No teas</p> : null}
      <input disabled={!admin} aria-label="Search" />
    </>
  )
}
```

- Lists need a `key`, so that rows keep their place when the list changes.
- A space between two things on one line is kept. Where a line ends there is none: write `{" "}`.
- A comment is `{/* … */}`: it is not in the page, and may hold quotes and braces.
- `null`, `true`, `false` and `undefined` show nothing.
- `href`, `src` and similar attributes refuse `javascript:` and other addresses that run code. There is no attribute for raw HTML.

## Children

```gleam
// ui/components/panel.lyngl
module shop/components

pub fn Panel(title: String, children: String = "") {
  return <section class="panel"><h2>{title}</h2>{children}</section>
}
```

## State

```gleam
// ui/components/stepper.lyngl
module shop/components

pub fn Stepper(label: String, start: Int = 1) {
  let n = state(start)
  let open = state(true)
  let double = n * 2

  return (
    <div>
      {label}: <b>{n}</b>, twice is {double}
      <button disabled={n <= 1} onClick={fn() { n = n - 1 }}>Less</button>
      <button onClick={fn() { n = n + 1 }}>More</button>
      <button onClick={fn() { open = !open }}>{open ? "Hide" : "Show"}</button>
      {open ? <small>Steps of one</small> : null}
    </div>
  )
}
```

`double` is computed from state, so it follows it. Assign a new value to change a list or an object:

```gleam
// ui/components/basket.lyngl
module shop/components

pub fn Basket() {
  let items = state([])
  let form = state({ name: "", gift: false })

  fn add() {
    items = [...items, form.name];
    form = { ...form, name: "" };
  }

  return (
    <div>
      <input value={form.name} onInput={fn(e) { form = { ...form, name: e.target.value } }} />
      <label><input type="checkbox" checked={form.gift} onChange={fn(e) { form = { ...form, gift: e.target.checked } }} /> Gift</label>
      <button onClick={add}>Add</button>
      <ol>
        {items.map((name, i) => (
          <li key={i}>{name} <button onClick={() => items = items.filter((_, j) => j != i)}>Remove</button></li>
        ))}
      </ol>
    </div>
  )
}
```

What a visitor typed or chose in an `<input>` or `<textarea>` before the page's JavaScript ran stays when it starts. The next render of that
markup shows the state again, so give the field a handler that stores what it holds. A `<select>` shows the state from the start.

| Declaration | |
| --- | --- |
| `let n = state(0)` | A value of this component, in the browser |
| `let name = prop(user.name)` | A value from the server that the browser code may read too. The page gets it when something on it can show it |
| `let cart = context("cart", {})` | Shared by all components on the page: [Shared Context](context.md) |
| `let rows = live("rows", first, "rows_list")` | Kept up to date: [Live Updates](live.md) |
| `let double = n * 2` | Follows the state it is made of |

## `if` and `case` that follow the state

```gleam
// ui/components/order.lyngl
module shop/components

pub fn Order() {
  let step = state("cart")
  let note = "Nothing is sent yet"

  if step == "paid" {
    return <p>Thank you! <button onClick={fn() { step = "cart" }}>Again</button></p>
  }
  if step == "pay" {
    note = "The last step"
  }

  let title = case step {
    "cart" -> "Your cart"
    "pay" -> "Payment"
    _ -> "Order"
  }

  return (
    <section>
      <h3>{title}</h3>
      <p>{note}</p>
      <button onClick={fn() { step = step == "cart" ? "pay" : "paid" }}>Next</button>
    </section>
  )
}
```

These are decided by the server for the first picture, and by the browser afterwards. A condition without state is decided by the server alone,
and the side that isn't shown isn't in the page:

```gleam
// ui/components/secret.lyngl
module shop/components

pub fn Secret() {
  let user = prop(call("current_user"))
  if is_null(user) {
    return <p>Please sign in</p>
  }
  return <p>The code is 1234</p>
}
```

A condition may have both in it. Then the server decides its own part:

```gleam
// ui/components/salary.lyngl
module shop/components

pub fn Salary(amount: Int, may_see: Bool = False) {
  let open = state(False)
  return (
    <p>
      <button onClick={fn() { open = !open }}>Salary</button>
      {may_see && open ? <b>{fmtMoney(amount)}</b> : null}
    </p>
  )
}
```

For somebody who may not see it, `amount` isn't in the page: not in its text, and not in its source either. It doesn't matter where the
condition stands (`open && may_see`, `case`, an attribute, an `if` above the markup, a variable that holds it, a function). Whoever may see it
gets the amount with the page, since the browser shows it without asking again.

What is sent, also when a condition hides it:

- What only state hides: `{open ? amount : ""}`. Everybody can look into the page's source.
- What the condition itself reads before it comes to the server's part: write `may_see && note != ""`, not `note != "" && may_see`.
- The rows of a list that the browser draws, whole, with all their fields. Leave out on the server what isn't for everybody. (A value from
  outside the list is sent if at least one row may show it.)
- An object, whole, when something reads a field of it.
- With conditions in loops (`for`, `while`) and on rows that are held in state, everything that stands behind them.

## Events

```gleam
// ui/components/events.lyngl
module shop/components

pub fn Events() {
  let said = state("")

  fn hello(name) {
    said = "Hello, " + name;
  }

  return (
    <div onMouseLeave={fn() { said = "" }}>
      <button onClick={fn() { said = "One statement" }}>Gleam's way</button>
      <button onClick={() => said = "The short way"}>Short</button>
      <button onClick={() => { hello("Ann"); console.log(said); }}>Several</button>
      <form onSubmit={e => { e.preventDefault(); hello(new FormData(e.target).get("who")); }}>
        <input name="who" onKeyDown={e => { if (e.key == "Escape") e.target.value = ""; }} />
      </form>
      <p>{said}</p>
    </div>
  )
}
```

Functions inside a component (`fn hello`) are for its handlers. `onMount` runs when the element appears.

## Server functions

```gleam
// ui/components/stock.lyngl
module shop/components

/// @Server
/// @RateLimit(30, 60)
pub fn in_stock(sku: String, count: Int = 1) {
  let left = call("stock_left", sku)
  return { ok: left >= count, left: left }
}

pub fn Stock(sku: String) {
  let answer = state(null)
  let busy = state(false)
  let error = state("")

  fn ask() {
    busy = true;
    error = "";
    try {
      answer = in_stock(sku, 2);
    } catch (err) {
      error = err.status == 429 ? "Too many questions" : err.message;
    }
    busy = false;
  }

  return (
    <p>
      <button disabled={busy} onClick={ask}>Is it there?</button>
      {answer ? (answer.ok ? "Yes" : "Only " + answer.left + " left") : ""}
      <span class="error">{error}</span>
    </p>
  )
}
```

- The browser waits for the answer at the call. Don't write `async` or `await`.
- Anyone can send such a request with any arguments. Types are checked (`"2"` isn't an `Int`); check everything else yourself, and put a guard
  on what isn't for everybody: [Auth](auth-and-middleware.md#guards).
- Only functions that some page calls answer at all.
- A function that stops with an error answers 500, and the visitor reads "Something went wrong" in production. Return what they should read.

## Server functions in Gleam

`call("name", …)` runs a function that your Gleam code registered. It works while rendering and in `@Server` functions:

```gleam
// src/stock.gleam
import lyn/db
import lyn/json.{JInt, JNull}
import lyn/rpc
import lyn/ssr

pub fn register() -> Nil {
  ssr.register_fn("stock_left", fn(args) {
    JInt(db.scalar_int("SELECT left FROM stock WHERE sku = ?", args, 0))
  })
  ssr.register_fn("current_user", fn(_args) { JNull })

  // one that handlers call directly, without a function in a .lyngl file
  rpc.register(rpc.RpcSpec(
    name: "stock_add",
    params: [
      rpc.ParamSpec("sku", "String", False, JNull),
      rpc.ParamSpec("count", "Int", True, JInt(1)),
    ],
    attrs: rpc.RouteAttrs(..rpc.empty_attrs(), permissions: ["stock.change"]),
    source_file: "src/stock.gleam",
    handler: fn(args, _req) {
      let assert [sku, count] = args
      case db.execute("UPDATE stock SET left = left + ? WHERE sku = ?", [count, sku]) {
        Ok(#(1, _)) -> Ok(JInt(db.scalar_int("SELECT left FROM stock WHERE sku = ?", [sku], 0)))
        Ok(_) -> Error(#(404, "We don't sell that"))
        Error(_) -> Error(#(500, "Please try again"))
      }
    },
  ))
}
```

The status and the text of `Error(#(404, "…"))` arrive in the handler as `err.status` and `err.message`.

## Helpers for both sides

A function that is neither a component nor `@Server` can be used in markup, handlers and server functions of its file:

```gleam
// ui/components/rating.lyngl
module shop/components

fn stars(n) {
  return "★".repeat(n) + "☆".repeat(5 - n)
}

pub fn Rating() {
  let n = state(3)
  return <button onClick={fn() { n = n % 5 + 1 }}>{stars(n)}</button>
}
```

## Drag and drop

```gleam
// ui/components/sorter.lyngl
module shop/components

pub fn Sorter() {
  let items = state(["Assam", "Ceylon", "Sencha"])
  let held = state("")

  fn drop(before) {
    const rest = items.filter(i => i != held);
    const at = rest.indexOf(before);
    items = before == held ? items : [...rest.slice(0, at), held, ...rest.slice(at)];
    held = "";
  }

  return (
    <ul>
      {items.map(i => (
        <li
          key={i}
          draggable="true"
          class={i == held ? "held" : ""}
          onDragStart={e => { held = i; e.dataTransfer.setData("text/plain", i); }}
          onDragOver={e => e.preventDefault()}
          onDrop={e => { e.preventDefault(); drop(i); }}
        >{i}</li>
      ))}
    </ul>
  )
}
```

## Pages without scripts

A page whose components have no state, no handlers and no `context()` is plain HTML and loads no script of its components.
