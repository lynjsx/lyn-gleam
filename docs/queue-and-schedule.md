# Jobs and Schedules

## Background jobs

```gleam
// src/export.gleam
import gleam/int
import lyn/auth
import lyn/batteries
import lyn/json.{JInt, JNull, JObj, JStr}
import lyn/rpc
import lyn/ssr

pub fn register() -> Nil {
  batteries.queue_register("export", fn(payload, job_id) {
    let rows = json.get_int(payload, "rows", 0)
    batteries.queue_report_progress(job_id, 50, "Halfway", "running", JNull)
    Ok(JObj([#("rows", JInt(rows))]))
  })

  rpc.register(rpc.RpcSpec(
    name: "start_export",
    params: [],
    attrs: rpc.RouteAttrs(..rpc.empty_attrs(), require_auth: True),
    source_file: "src/export.gleam",
    handler: fn(_args, _req) {
      let owner = json.get_str(auth.user(), "id", "")
      let payload = JObj([#("rows", JInt(100))])
      case batteries.queue_dispatch("export", payload, "default", 0, owner) {
        Ok(id) -> Ok(JInt(id))
        Error(_) -> Error(#(500, "Please try again"))
      }
    },
  ))

  ssr.register_fn("export_progress", fn(args) {
    let id = case args {
      [n, ..] -> json.as_int(n, 0)
      [] -> 0
    }
    case batteries.queue_is_owner(id, auth.user()), batteries.queue_job_progress(id) {
      True, Ok(progress) -> progress
      _, _ -> JObj([#("message", JStr("There is no export " <> int.to_string(id)))])
    }
  })
}
```

```gleam
// ui/pages/export.lyngl
module shop/pages

/// @Server
/// @Auth
pub fn export_progress(id: Int) {
  return call("export_progress", id)
}

/// @Auth
pub fn Export() {
  let job = state(empty_obj())

  fn watch(id) {
    job = export_progress(id);
    if (job.status == "queued" || job.status == "running") setTimeout(() => watch(id), 1000);
  }

  return (
    <main>
      <button onClick={() => watch(start_export())}>Export</button>
      <progress max="100" value={job.progress || 0}></progress> {job.message}
    </main>
  )
}
```

```bash
lyngl queue:work            # in a process of its own
```

| | |
| --- | --- |
| `queue_dispatch(name, payload, queue, delay, owner)` | Gives the job's id. `delay` in seconds |
| `queue_dispatch_unique(key, name, …)` | Gives the job that is there already, when one with this key waits or runs |
| `queue_job_progress(id)` | `status` (`queued`, `running`, `completed`, `failed`), `progress`, `message`, `result` |
| `queue_is_owner(id, user)` | Job ids are numbers in a row: ask before showing one |

A job that gives `Error`, or crashes, is tried three times with a growing pause. One that says nothing for five minutes counts as lost and runs
again, so long jobs report progress, and jobs must bear running twice. Jobs need the database.

## Schedules

```gleam
// src/nightly.gleam
import lyn/batteries
import lyn/db

pub fn register() -> Nil {
  batteries.schedule_call("clean-up", "0 3 * * *", "Removes old drafts", fn() {
    let _ = db.execute("DELETE FROM drafts WHERE created_at < unixepoch() - 604800", [])
    Nil
  })
  batteries.schedule_call("digest", "30 8 * * mon-fri", "Morning mail", fn() { Nil })
}
```

```bash
lyngl schedule:work         # runs them at their times
lyngl schedule:list
* * * * * lyngl schedule:run /srv/shop     # or in a crontab
```

Minute, hour, day, month, weekday: `*/15 * * * *`, `0 9-17 * * mon`, `@daily`, `@hourly`. The clock is the server's. A task whose time
can't be read never runs: `lyngl schedule:list`, Studio and the log say what is wrong with it, and the other tasks go on.

When the clocks change: a task of every minute or every few minutes (`*/15 * * * *`, `0 * * * *`) runs in both of the two hours in autumn,
and one with a fixed hour (`30 2 * * *`) once. In spring, a time in the hour that is left out runs right after it.

While developing, [Studio's Activity tab](studio.md#activity-what-the-app-does-when-nobody-looks) shows when each runs next and how it went, and
runs one when you ask.
