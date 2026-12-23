//// `<textarea value={…}>`: the server writes the value as the element's text, and the
//// browser's runtime keeps it when it takes over a block.

import bench
import gleam/string
import gleeunit/should
import lyn/json.{JStr}
import lyn/testing

const page =
  "module app/pages

pub fn Home() {
  let t = state(\"saved <text>\")
  let lines = state(\"\\nsecond\")
  let old = state(\"\\r\\nthird\")
  let none = state(null)
  let n = state(0)
  let open = state(true)
  let rows = state([{ id: 1, n: \"one\" }, { id: 2, n: \"two\" }])
  return <form>
    <button onClick={() => n = n + 1}>More</button>
    <button onClick={() => t = \"new\"}>New</button>
    <p>{open ? <b>{n}<textarea class=\"value\" value={t} onInput={ev => t = ev.target.value}></textarea></b> : <i>closed</i>}</p>
    <p>{open ? <b>{n}<textarea class=\"lines\" value={lines}></textarea><textarea class=\"old\" value={old}></textarea><textarea class=\"empty\" value={none}></textarea></b> : null}</p>
    <div>{rows.map(r => <p key={r.id}>{r.n}<textarea class={\"row\" + r.id} value={r.n}></textarea></p>)}</div>
  </form>
}
"

pub fn a_prefilled_textarea_keeps_its_text_test() {
  use b <- bench.with("textarea", [#("ui/pages/index.lyngl", page)], fn(_) {
    Nil
  })
  let res = testing.get(b.tc, "/")
  bench.is(res, 200)
  let html = testing.body_str(res)
  // (a browser leaves out the first line break after the tag)
  bench.contains(html, ">\n\nsecond</textarea>")
  bench.contains(html, ">\n\r\nthird</textarea>")
  bench.contains(html, ">saved &lt;text&gt;</textarea>")
  string.contains(html, "<textarea class=\"empty\"></textarea>")
  |> should.be_true
  let assert Ok(out) =
    testing.browser_eval(
      [#("/", res)],
      "/",
      [],
      "const all = [...document.querySelectorAll('textarea')];
       const area = c => document.querySelector('textarea[class=\"' + c + '\"]');
       const values = () => ['value', 'empty', 'row1', 'row2'].map(c => area(c).value).join('|');
       const button = i => document.querySelectorAll('button')[i];
       const out = [values()];
       const same = area('value');
       button(0).dispatchEvent({ type: 'click' }); await settle(20);
       out.push(values(), String(same === area('value')));
       button(1).dispatchEvent({ type: 'click' }); await settle(20);
       out.push(values(), area('value').defaultValue);
       return out.join(' / ');",
    )
  json.get(out, "errors") |> json.encode |> should.equal("[]")
  json.get(out, "result")
  |> should.equal(JStr(
    "saved <text>||one|two / saved <text>||one|two / true / new||one|two / new",
  ))
}
