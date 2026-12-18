# The Language of `.lyngl`

Markup and handlers are written in a small language: JavaScript's expressions, with Gleam's `case`, `|>`, `<>` and `fn`. The same code gives
the same result on the server and in the browser. Types are checked for the arguments of server functions and pages only.

```gleam
// ui/pages/language.lyngl
module tour/pages

fn size(n) {
  return case n {
    0 -> "none"
    1 | 2 -> "few"
    x if x > 100 -> "too many"
    _ -> "many"
  }
}

pub fn Tour(name: String = "ana maria") {
  let n = state(2)
  let teas = [{ name: "Assam", price: 4.5 }, { name: "Sencha", price: 9.5 }]
  let total = teas.reduce((sum, t) => sum + t.price, 0)
  let first = teas[0]

  return (
    <dl>
      <dt>Text</dt>
      <dd>{"Hello, " <> name} {upper(name)} {name |> initials} {name.split(" ").join("-")}</dd>
      <dt>Numbers</dt>
      <dd>{7 / 2} {7 % 4} {(1234.5).toFixed(2)} {fmtMoney(1234.5)} {Math.max(n, 3)}</dd>
      <dt>Choices</dt>
      <dd>{size(n)} {n > 1 ? "more" : "one"} {n == 2 && "two"} {null ?? "nothing"}</dd>
      <dt>Lists</dt>
      <dd>{total} {teas.length} {first.name} {teas.find(t => t.price > 5)?.name}</dd>
      <dt>Objects</dt>
      <dd>{Object.keys({ ...first, sold: True }).join()} {JSON.stringify(first)}</dd>
      <dd><button onClick={fn() { n = n + 1 }}>More</button></dd>
    </dl>
  )
}
```

## On both sides

| | |
| --- | --- |
| Values | `String`, `Number`, `Boolean`, `parseInt`, `parseFloat`, `isNaN`, `is_null`, `not`, `str`, `int`, `empty_obj` |
| Text | `upper`, `lower`, `initials`, `encodeURIComponent`; methods such as `trim`, `split`, `slice`, `replace`, `includes`, `startsWith`, `padStart`, `repeat` |
| Numbers | `toFixed`, `Math`, `fmt(1234.5)` is `1,234.50`, `fmtMoney(1234.5)` is `$1,235`, `fmtPhp(1234.5)` is `₱1,234.50` |
| Lists | `map`, `filter`, `find`, `findIndex`, `some`, `every`, `reduce`, `includes`, `indexOf`, `slice`, `concat`, `flat`, `flatMap`, `join`, `reverse`, `sort`, `at` |
| Objects | `Object.keys`, `values`, `entries`, `assign`; `Array.isArray`, `JSON.stringify` |
| Permissions | `allowed("tasks.delete")`, `permission="tasks.delete"` on an element |

Numbers are JavaScript's: `7 / 2` is `3.5`, also between whole numbers.

## Statements

`let`, `const`, `var`, `if`, `else`, `return`, `for (const x of list)`, `for (let i = 0; …)`, `while`, `break`, `continue`, `try`, `catch`,
`finally`, `throw`, and `fn` inside a component.

## In handlers only

`window`, `document`, `localStorage`, `setTimeout`, `fetch`, `confirm`, `Date` and the rest of the browser, and:

```gleam
// ui/pages/handlers.lyngl
module tour/pages

pub fn Handlers() {
  let name = state("")

  fn picked(e) {
    const answer = uploadFile("/api/photos", e.target.files[0]);
    name = answer.name;
  }

  return (
    <p>
      <input type="file" onChange={picked} /> {name}
      <button onClick={() => navigate("/done")}>Done</button>
    </p>
  )
}
```

## On the server only

| | |
| --- | --- |
| `call("name", a, b)` | A function that your Gleam code registered: [Components](components.md#server-functions-in-gleam) |
| `can("gate")` | [Gates](auth-and-middleware.md#gates) |
| `date_iso()`, `date_add_days(7)` | Today, and in a week, as `2026-12-19` |
| `Page.title`, `Page.head`, `Page.redirect`, `Page.not_found`, `Page.path` | [Pages](pages.md) |

## What is an error

`lyngl check` reports names that don't exist, server functions and `call` in places where the browser would need them, `async` and `await`,
`state()` inside an `if`, and annotations that nothing asks.
