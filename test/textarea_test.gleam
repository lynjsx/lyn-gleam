//// `<textarea value={…}>`: the server writes the value as the element's text, and the
//// browser's runtime keeps it when it takes over a block.

import bench
import gleam/list
import gleam/string
import gleeunit/should
import lyn/json.{JArr, JStr}
import lyn/testing

const page =
  "module app/pages

pub fn Home() {
  let t = state(\"saved <text>\")
  let lines = state(\"\\nsecond\")
  let old = state(\"\\r\\nthird\")
  let none = state(null)
  let yes = state(true)
  let no = state(false)
  let n = state(0)
  let open = state(true)
  let rows = state([{ id: 1, n: \"one\" }, { id: 2, n: \"two\" }])
  return <form>
    <button onClick={() => n = n + 1}>More</button>
    <button onClick={() => t = \"new\"}>New</button>
    <p>{open ? <b>{n}<textarea class=\"value\" value={t} onInput={ev => t = ev.target.value}></textarea></b> : <i>closed</i>}</p>
    <p>{open ? <b>{n}<textarea class=\"lines\" value={lines}></textarea><textarea class=\"old\" value={old}></textarea><textarea class=\"empty\" value={none}></textarea><textarea class=\"yes\" value={yes}></textarea><textarea class=\"no\" value={no}></textarea></b> : null}</p>
    <div>{open ? <section><b>x</b><i>{n}</i>{t != \"\" ? <u><textarea class=\"hole\" value={t}></textarea><textarea class=\"holechild\">{t}</textarea><textarea class=\"both\" value={t}>child {n}</textarea></u> : null}</section> : null}</div>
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
  bench.contains(html, "<textarea class=\"yes\">1</textarea>")
  bench.contains(html, "<textarea class=\"no\"></textarea>")
  let assert Ok(out) =
    testing.browser_eval(
      [#("/", res)],
      "/",
      [],
      "const all = [...document.querySelectorAll('textarea')];
       const area = c => document.querySelector('textarea[class=\"' + c + '\"]');
       const values = () => ['value', 'empty', 'yes', 'no', 'lines', 'old', 'row1', 'row2', 'hole', 'holechild', 'both'].map(c => area(c).value).join('|');
       const button = i => document.querySelectorAll('button')[i];
       const out = [values()];
       const same = area('value');
       button(0).dispatchEvent({ type: 'click' }); await settle(20);
       out.push(values(), String(same === area('value')));
       button(1).dispatchEvent({ type: 'click' }); await settle(20);
       out.push(values(), area('value').defaultValue);
       out.push(area('hole').defaultValue);
       return JSON.stringify(out);",
    )
  json.get(out, "errors") |> json.encode |> should.equal("[]")
  let rest = "||1||\nsecond|\nthird|one|two|"
  json.get(out, "result")
  |> should.equal(
    JStr(
      json.encode(
        JArr(list.map(
          [
            "saved <text>" <> rest <> "saved <text>|saved <text>|saved <text>",
            "saved <text>" <> rest <> "saved <text>|saved <text>|saved <text>",
            "true",
            "new" <> rest <> "new|new|new",
            "new",
            "new",
          ],
          JStr,
        )),
      ),
    ),
  )
}
