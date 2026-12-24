//// The names of source files. `card.lyngl` and `card.lgleam` are the same kind of file: a
//// project may use either extension, or both side by side. `"extension"` in lyn.json says
//// which one the generators write.

import gleam/list
import gleam/result
import gleam/string
import lyn/exact
import lyn/ffi

/// The extensions that a source file may have, the default first.
pub const extensions = ["lyngl", "lgleam"]

pub const default = "lyngl"

/// Whether a file with this name or path is a source file.
pub fn is(path: String) -> Bool {
  result.is_ok(split(base(path)))
}

/// The file's name without its folder and extension: `ui/pages/index.lgleam` is `index`.
pub fn name(path: String) -> String {
  let file = base(path)
  result.unwrap(split(file), file)
}

/// The path without the extension of a source file; another path as it is.
pub fn without_extension(path: String) -> String {
  let file = base(path)
  case split(file) {
    Ok(name) -> exact.drop_end(path, exact.length(file) - exact.length(name))
    Error(_) -> path
  }
}

/// Where a generator writes `name` in a folder: the file that is there with either
/// extension, so that a component never gets a second file beside its first; else a new
/// one with this extension.
pub fn target(folder: String, name: String, extension: String) -> String {
  existing(folder, name)
  |> result.unwrap(folder <> "/" <> name <> "." <> extension)
}

/// The file that is there for `name`, with either extension.
pub fn existing(folder: String, name: String) -> Result(String, Nil) {
  list.map(extensions, fn(e) { folder <> "/" <> name <> "." <> e })
  |> list.find(fn(path) { ffi.file_exists(path) || ffi.is_symlink(path) })
}

fn base(path: String) -> String {
  result.unwrap(list.last(exact.split(path, "/")), path)
}

/// (a file that is called `.lyngl` has no name)
fn split(file: String) -> Result(String, Nil) {
  list.find_map(extensions, fn(e) {
    case string.ends_with(file, "." <> e) && file != "." <> e {
      True -> Ok(exact.drop_end(file, exact.length(e) + 1))
      False -> Error(Nil)
    }
  })
}
