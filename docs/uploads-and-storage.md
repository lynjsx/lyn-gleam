# Uploads and Storage

## An upload

```gleam
// ui/pages/photo.lyngl
module album/pages

pub fn Photo() {
  let url = state("")
  let error = state("")
  let busy = state(false)

  fn picked(e) {
    const file = e.target.files[0];
    if (!file) return;
    busy = true;
    error = "";
    try {
      url = uploadFile("/api/photos", file).url;
    } catch (err) {
      error = err.message;
    }
    busy = false;
  }

  return (
    <main>
      <input type="file" accept="image/*" disabled={busy} onChange={picked} />
      <p class="error">{error}</p>
      {url ? <img src={url} alt="Your photo" /> : null}
    </main>
  )
}
```

```gleam
// src/photos.gleam
import gleam/list
import gleam/string
import lyn/app
import lyn/batteries
import lyn/crypto
import lyn/html
import lyn/http
import lyn/json.{JObj, JStr}
import lyn/rpc

pub fn boot(app_id: String, project_dir: String) -> Nil {
  // links to its files start with /photos
  batteries.storage_register_local("photos", project_dir <> "/storage/photos", "/photos", "")
  let members = rpc.RouteAttrs(..rpc.empty_attrs(), require_auth: True)
  app.add_endpoint(app_id, "POST", "/api/photos", "add_photo", members, [], add)
}

fn add(req: http.Request, _params) -> http.Response {
  case req.files {
    [] -> answer(422, "error", "Please choose a file")
    [file, ..] -> {
      // what the file is, by its content; its name and type are the visitor's words
      let kind = html.sniff_mime(file.data, file.filename)
      case list.contains(["image/png", "image/jpeg"], kind), file.size > 5_000_000 {
        False, _ -> answer(422, "error", "PNG or JPEG, please")
        _, True -> answer(422, "error", "At most 5 MB, please")
        True, False -> {
          let key = crypto.random_hex(16) <> string.replace(kind, "image/", ".")
          let assert Ok(_) = batteries.storage_put("photos", key, file.data)
          let assert Ok(link) = batteries.storage_temporary_url("photos", key, 3600)
          answer(201, "url", link)
        }
      }
    }
  }
}

fn answer(status: Int, name: String, text: String) -> http.Response {
  http.response_json(JObj([#(name, JStr(text))]), status)
}
```

The whole request may have 12 MB; `LYN_MAX_BODY` changes that (in bytes).

## Storage

| Function | |
| --- | --- |
| `storage_put(disk, key, bytes)` | Writes a file, `"2026/june.pdf"` |
| `storage_get(disk, key)` | Its bytes |
| `storage_delete(disk, key)` | |
| `storage_temporary_url(disk, key, seconds)` | A link that works that long, for whoever has it |

A key can't leave the disk's folder: `../` and links to other places are errors. The links are signed with `APP_KEY`. Pictures open in the
browser; every other file is a download, so that nothing in it runs as a page of yours.

## S3

```gleam
// src/cloud.gleam
import lyn/batteries
import lyn/env

pub fn register() -> Nil {
  batteries.storage_register_s3(
    "photos",
    env.get("S3_BUCKET", ""),
    env.get("S3_REGION", "eu-central-1"),
    env.get("S3_KEY", ""),
    env.get("S3_SECRET", ""),
  )
}
```

For MinIO and other servers, `storage_register_s3_at` takes an `S3Disk` with the `endpoint`, and `ca_file` for a certificate of your own.
