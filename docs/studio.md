# Lyn Studio

`lyngl dev` serves development tools at `/_lyn/studio`:

| Screen | Shows |
| --- | --- |
| Overview | Counts of pages, components and functions, and the environment with secrets masked |
| Routes | Pages, endpoints and server functions |
| Components | The component graph: props, what renders what, layouts, and who reads or writes each context |
| Database | Tables and their rows |
| Jobs | Waiting, running, done and failed |
| Profiler | The last requests: status, time, SQL statements, errors |

It answers only this computer, under the name `localhost` or its address, and not a page of another site. Another name you use for it goes
into `LYN_ALLOWED_HOSTS`. In production it doesn't exist.

## Components: the component graph

The Components screen draws the project from the compiler's own reading of the `.lyngl` files:

- Every component as a box: pages (with their route), layouts and components, in columns from the pages to what they
  render. A page is the first component of a file under `ui/pages` (its address comes from the file, or from
  `/// @Route("/path")`), or any component with `@Route`; a layout is the first component of a `layout.lyngl`. The
  page for what isn't found (`not_found.lyngl`) is a page without a route.
- **Renders**: an arrow from a component to each component tag in its markup, also inside `{…}`, loops and attribute
  values, labelled with the attributes it passes (`title, count, children`). A layout's dashed arrow points to the pages
  it wraps: the layout of `ui/pages` outermost, then those of the folders.
- **Contexts**: the shared values of `let cart = context("cart", [])` as round boxes. An orange arrow goes from each
  component that writes one (code that assigns to its variable, as `onClick={() => cart = [...cart, sku]}`, or
  `context_set("cart", …)` while the server renders the page), a dotted one to each component that only reads it. The
  app's Gleam code that calls `context_set("…", …)` is listed as a writer too.
- Click a box for its details: the props with their types and defaults as written, what it renders and with which
  attributes, who renders it (and a required prop they leave out), the layouts around it, and its contexts. Clicking a
  context lists who writes and who reads it.
- The list on the left filters by name, route or file; scroll to zoom and drag to move. Components that nothing
  renders, and files that couldn't be read, are listed when nothing is selected: a file with a syntax error is
  reported and the rest of the graph is still drawn.

`GET /_lyn/studio/api/graph` answers the same data as JSON, with the same guards as the rest of Studio:

```
{ components: [{ id, name, file, line, kind, route, layouts,
                 props: [{ name, type, required, default }],
                 renders: [{ component, tag, props, line }],
                 contexts: [{ id, key, kind, access, variable }] }],
  contexts: [{ id, key, kind, default, readers, writers }],
  problems: [{ file, line, message }] }
```

A component's `id` is its full name (`shop/components.Card`), `file` is the path from the app's folder, and a tag that
names no component has `component: null`. Every context has the kind `client` (its `id` is `client:cart`): Lyn-Gleam
has no separate context on the server, `context_set` gives the shared one its value before the page is sent. Every
Lyn port answers in this shape and draws it with the same view.
