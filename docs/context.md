# Shared Context

`context(name, first)` is a value that all components on the page share. Whoever assigns to it updates the others.

```gleam
// ui/components/cart.lyngl
module shop/components

pub fn CartCount() {
  let cart = context("cart", [])
  return <b>{cart.length} in the cart</b>
}

pub fn AddToCart(sku: String) {
  let cart = context("cart", [])
  let there = cart.includes(sku)
  return <button disabled={there} onClick={() => cart = [...cart, sku]}>{there ? "In the cart" : "Add"}</button>
}
```

```gleam
// ui/pages/index.lyngl
module shop/pages

import shop/components.{AddToCart, CartCount}

pub fn Shop() {
  return (
    <main>
      <CartCount />
      <AddToCart sku="sencha" />
      <AddToCart sku="oolong" />
    </main>
  )
}
```

With `"navigation": "spa"` the value stays while the visitor goes from page to page. A full load starts again with the first value.

## Starting with the server's value

The first component that asks gives the first value. A layout can read it from the server:

```gleam
// ui/pages/layout.lyngl
module shop/pages

pub fn ShopLayout(children: String = "") {
  let user = context("user", call("current_user"))
  return (
    <div>
      <header>{user ? user.name : <a href="/login">Sign in</a>}</header>
      {children}
    </div>
  )
}
```

```gleam
// src/users.gleam
import lyn/auth
import lyn/ssr

pub fn register() -> Nil {
  ssr.register_fn("current_user", fn(_args) { auth.user() })
}
```

Everything in a context can be read in the browser. Give it only what this visitor may see.

## Props or context

Props are fixed when the page is rendered: a child doesn't follow its parent's state through them. Use `context()` for that.

## Messages from anywhere

`lyngl ui:add Toast` copies a component that shows what others put in the context `toast`:

```gleam
// ui/components/save.lyngl
module shop/components

pub fn Save() {
  let toast = context("toast", "")
  return <button onClick={() => toast = "Saved"}>Save</button>
}
```
