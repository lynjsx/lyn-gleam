//// lyn.json (`lyn/config`), `.env` (`lyn/env`) and what a call to Studio's API may send
//// (`lyn/dev_json`): right, wrong and old values.

import bench
import gleam/list
import gleam/result
import gleam/string
import gleeunit/should
import lyn/app
import lyn/config.{type ProjectConfig}
import lyn/dev_json.{Refused}
import lyn/env
import lyn/ffi
import lyn/http
import lyn/json.{type JVal, JArr, JBool, JFloat, JInt, JNull, JObj, JStr}

/// The settings of a folder with these files, and what was said about them.
fn loaded(files: List(#(String, String))) -> #(ProjectConfig, List(String)) {
  ffi.kv_clear_prefix("notice:")
  let dir = bench.folder("config é", files)
  let cfg = config.load(dir <> "/")
  ffi.rm_rf(dir)
  let said = ffi.kv_keys_prefix("notice:") |> list.map(string.drop_start(_, 7))
  #(cfg, list.sort(said, string.compare))
}

fn of_text(text: String) -> #(ProjectConfig, List(String)) {
  loaded([#("lyn.json", text)])
}

pub fn without_a_file_everything_is_standard_test() {
  let #(cfg, said) = loaded([])
  said |> should.equal([])
  config.check(cfg) |> should.equal(Ok(Nil))
  #(cfg.sources, cfg.pages_dir, cfg.components_dir, cfg.public_dir)
  |> should.equal(#(["ui"], "ui/pages", "ui/components", "public"))
  #(cfg.cache_dir, cfg.navigation, cfg.bootstrap, cfg.database)
  |> should.equal(#(".lyn-cache", "spa", "", ""))
  #(cfg.migrations_dir, cfg.port, cfg.name, config.admin_title(cfg))
  |> should.equal(#("database/migrations", 8080, "", "Lyn Admin"))
  // The same as in the file that `lyngl new` writes
  let #(new, said) =
    of_text(config.standard_file("Shop \"x\" </script>", "lgleam"))
  said |> should.equal([])
  new.name |> should.equal("Shop \"x\" </script>")
  #(cfg.extension, new.extension) |> should.equal(#("lyngl", "lgleam"))
  config.ProjectConfig(
    ..new,
    root_dir: cfg.root_dir,
    name: "",
    bootstrap: "",
    database: "",
    extension: "lyngl",
  )
  |> should.equal(cfg)
  // The standard bootstrap counts also when lyn.json doesn't name it
  let #(with_boot, _) = loaded([#("src/boot.gleam", "")])
  with_boot.bootstrap |> should.equal("src/boot.gleam")
}

pub fn every_key_test() {
  let #(cfg, said) =
    of_text(
      "\u{FEFF}{\r\n\"name\": \" Büro 😀 \",\r\n \"sources\": {\"ui/\": \"App\", \"more\": \"More\"}, \"pages\": \"ui/views/\", \"components\": \"/abs/kit\",
      \"public\": \"web\", \"cache\": \"tmp\", \"navigation\": \"ssr\", \"bootstrap\": \"src/shop/boot.gleam\", \"database\": \"data/a b.sqlite\",
      \"migrations\": \"sql\", \"port\": 0, \"something\": {\"of\": \"another port\"}}\r\n",
    )
  said |> should.equal([])
  config.check(cfg) |> should.equal(Ok(Nil))
  #(cfg.name, config.admin_title(cfg), cfg.sources, cfg.pages_dir)
  |> should.equal(#("Büro 😀", "Büro 😀 Admin", ["ui", "more"], "ui/views"))
  #(cfg.components_dir, cfg.public_dir, cfg.cache_dir, cfg.navigation)
  |> should.equal(#("/abs/kit", "web", "tmp", "mpa"))
  #(cfg.bootstrap, cfg.database, cfg.migrations_dir, cfg.port)
  |> should.equal(#("src/shop/boot.gleam", "data/a b.sqlite", "sql", 0))
  config.module_of(cfg.bootstrap) |> should.equal("shop@boot")
  config.resolve("/p", cfg.components_dir) |> should.equal("/abs/kit")
  config.resolve("/p", "ui") |> should.equal("/p/ui")
  config.resolve("/p", "") |> should.equal("")
  config.strip_trailing_slash("a///") |> should.equal("a")
  config.strip_trailing_slash("/") |> should.equal("/")

  { of_text("{\"pages\": false}").0 }.pages_dir |> should.equal("")
  { of_text("{\"sources\": \"code\"}").0 }.sources |> should.equal(["code"])
  { of_text("{\"sources\": [\"a/\", \"b\"]}").0 }.sources
  |> should.equal(["a", "b"])
  { of_text("{\"navigation\": \"mpa\"}").0 }.navigation |> should.equal("mpa")
}

/// Each wrong value is named with its key, once, and the other keys still count.
pub fn wrong_values_are_named_test() {
  let boot =
    "the path of a Gleam file in src/, like \"src/boot.gleam\" (Gleam compiles only what is there)"
  let text = "a text"
  let filled = "a text that isn't empty"
  let port = "a port number (1 to 65535)"
  list.each(
    [
      #("name", "5", "the app's name, a text", False),
      #("name", "\"  \"", "the app's name", False),
      #("title", "[]", "the app's name, a text", False),
      #("pages", "true", text, False),
      #("pages", "\"\"", filled, False),
      #("components", "7", text, False),
      #("extension", "\".lgleam\"", "\"lyngl\" or \"lgleam\"", False),
      #("extension", "\"LGLEAM\"", "\"lyngl\" or \"lgleam\"", False),
      #("extension", "5", "\"lyngl\" or \"lgleam\"", False),
      #("public", "{}", text, False),
      #("cache", "\"a\\u0000b\"", filled, False),
      #("navigation", "\"turbo\"", "\"spa\" or \"mpa\"", False),
      #("database", "false", text, False),
      #("migrations", "[\"a\"]", text, False),
      #("port", "\"8080\"", port, False),
      #("port", "-1", port, False),
      #("port", "65536", port, False),
      #("port", "80.5", port, False),
      #("sources", "[]", "a list of folders, like [\"ui\"]", True),
      #("sources", "[\"ui\", 5]", "a list of folders, like [\"ui\"]", True),
      #("sources", "[\"\"]", "a list of folders, like [\"ui\"]", True),
      #("sources", "\"\"", "a list of folders, like [\"ui\"]", True),
      #("sources", "{}", "a list of folders, like [\"ui\"]", True),
      #("bootstrap", "\"boot.php\"", boot, True),
      #("bootstrap", "\"src/../x.gleam\"", boot, True),
      #("bootstrap", "\"/etc/x.gleam\"", boot, True),
      #("bootstrap", "7", boot, True),
      #("boot_module", "\"My App\"", "the name of a Gleam module", True),
      #("boot_module", "7", "the name of a Gleam module", True),
    ],
    fn(c) {
      let #(key, value, wanted, stops) = c
      let #(cfg, said) =
        of_text("{\"" <> key <> "\": " <> value <> ", \"unknown\": 1}")
      let problem = "lyn.json: \"" <> key <> "\" must be " <> wanted
      #(key, value, config.check(cfg))
      |> should.equal(#(key, value, Error([problem])))
      #(key, value, cfg.stops != []) |> should.equal(#(key, value, stops))
      #(key, value, list.contains(said, problem <> " (the default is used)"))
      |> should.equal(#(key, value, !stops))
    },
  )
  // Two wrong keys: both named, and what is right is used
  let #(cfg, _) = of_text("{\"port\": true, \"public\": 1, \"name\": \"Shop\"}")
  let assert Error([_, _]) = config.check(cfg)
  #(cfg.name, cfg.port, cfg.public_dir)
  |> should.equal(#("Shop", 8080, "public"))
}

pub fn a_file_that_is_not_json_test() {
  list.each(["", "{", "[]", "null", "\"a\"", "{\"a\" 1}", "{} {}"], fn(text) {
    let #(cfg, _) = of_text(text)
    let assert Error([problem]) = config.check(cfg)
    bench.contains(problem, "/lyn.json isn't a JSON object. Fix it")
    #(text, cfg.stops) |> should.equal(#(text, [problem]))
    cfg.pages_dir |> should.equal("ui/pages")
  })
  // Not UTF-8, and a folder of that name
  let dir = bench.folder("config-bytes", [])
  use <- ffi.ensure(_, fn() { ffi.rm_rf(dir) })
  ffi.write_file_bin(dir <> "/lyn.json", <<
    "{\"name\": \"":utf8,
    0xFF,
    "\"}":utf8,
  >>)
  |> should.be_ok
  let assert [problem] = config.load(dir).stops
  bench.contains(problem, "isn't a JSON object")
  ffi.mkdir_p(dir <> "/folder/lyn.json") |> should.be_ok
  let assert [problem] = config.load(dir <> "/folder").stops
  bench.contains(problem, "can't be read")
}

/// Older keys and folders: still read, each with one line that names the new one. With
/// both, the new one counts.
pub fn older_projects_still_work_test() {
  let #(cfg, said) =
    loaded([
      #("lyn.json", "{\"title\": \"Old\", \"boot_module\": \"shop@boot\"}"),
      #("migrations/001_a.sql", "SELECT 1;"),
      #("src/page.lyngl", ""),
    ])
  config.check(cfg) |> should.equal(Ok(Nil))
  #(cfg.name, cfg.bootstrap, cfg.migrations_dir, cfg.sources)
  |> should.equal(#("Old", "src/shop/boot.gleam", "migrations", ["ui", "src"]))
  said
  |> should.equal([
    "The migrations folder is now database/migrations (migrations/ is still read)",
    "lyn.json: \"boot_module\": \"my_app\" is now \"bootstrap\": \"src/my_app.gleam\"",
    "lyn.json: \"title\" is now \"name\"",
  ])

  let #(cfg, _) =
    loaded([
      #(
        "lyn.json",
        "{\"title\": \"Old\", \"name\": \"New\", \"boot_module\": \"old\", \"bootstrap\": \"src/new.gleam\"}",
      ),
      #("migrations/001_a.sql", ""),
      #("database/migrations/001_a.sql", ""),
    ])
  #(cfg.name, cfg.bootstrap, cfg.migrations_dir)
  |> should.equal(#("New", "src/new.gleam", "database/migrations"))
  { of_text("{\"boot_module\": \"\"}").0 }.bootstrap |> should.equal("")
}

// --- .env ---

pub fn a_file_of_variables_test() {
  bench.clean()
  let dir =
    bench.folder("env", [
      #(
        ".env",
        "\u{FEFF}FIRST=1\r\n# NO=1\r\nexport SECOND = \"two = 2\" \r\n\r\nTHIRD='ü 😀'\r\nNOTHING=\r\nB AD=1\r\n=5\r\nno line\r\nNUL=a\u{0000}b\r\nFIRST_TOKEN=abcdefgh\r\nLONG_KEY=0123456789abcdef\r\n",
      ),
    ])
  use <-
    ffi.ensure(_, fn() {
      ffi.rm_rf(dir)
      bench.clean()
    })
  env.load(dir <> "/.env") |> should.equal(Ok(Nil))
  env.load(dir <> "/none") |> should.be_error
  env.file_keys()
  |> should.equal([
    "FIRST", "FIRST_TOKEN", "LONG_KEY", "NOTHING", "SECOND", "THIRD",
  ])
  list.map(["FIRST", "SECOND", "THIRD", "NOTHING", "NONE"], env.get(_, "-"))
  |> should.equal(["1", "two = 2", "ü 😀", "", "-"])
  // The ends of a long value, and nothing of a short one, not even its length
  env.masked_all()
  |> should.equal([
    #("FIRST", "••••••••"),
    #("FIRST_TOKEN", "ab••••••••gh"),
    #("LONG_KEY", "0123••••••••cdef"),
    #("NOTHING", ""),
    #("SECOND", "••••••••"),
    #("THIRD", "••••••••"),
  ])
  env.file_value("SECOND") |> should.equal(Ok("two = 2"))
  env.file_value("PATH") |> should.equal(Error(Nil))
  // What the program sets wins, and only the file's names can be asked for
  env.set_var("FIRST", "mine")
  env.get("FIRST", "") |> should.equal("mine")
  env.get_outside_file("FIRST", "") |> should.equal("mine")
  env.unset_var("FIRST")
  env.get_outside_file("FIRST", "none") |> should.equal("none")
  env.get("FIRST", "") |> should.equal("1")
}

pub fn comments_and_quotes_test() {
  bench.clean()
  let dir = bench.folder("env-comments", [])
  list.each(
    [
      #("\"production\" # live", "production"),
      #("'a b'\t# x \"y\"", "a b"),
      #("production # live", "production"),
      #("production\t#live", "production"),
      #("# only a comment", ""),
      #("\"a # b\"", "a # b"),
      #("'a #b' # c", "a #b"),
      #("\"\" # nothing", ""),
      #("a#b", "a#b"),
      #("https://x.example/#top", "https://x.example/#top"),
      #("\"a\"#b", "\"a\"#b"),
      #("\"a\" b", "\"a\" b"),
      #("'it's'", "it's"),
      #("\"open", "\"open"),
      #("\"", "\""),
      #("x\"y\"", "x\"y\""),
    ],
    fn(c) {
      ffi.write_file_utf8(dir <> "/.env", "V=" <> c.0 <> "\n") |> should.be_ok
      env.load(dir <> "/.env") |> should.be_ok
      #(c.0, env.get("V", "-")) |> should.equal(#(c.0, c.1))
    },
  )
  ffi.rm_rf(dir)
  bench.clean()
}

/// What the process was given wins over the file.
pub fn the_environment_wins_over_the_file_test() {
  bench.clean()
  let dir = bench.folder("env-order", [#(".env", "LYN_T_ORDER=file\n")])
  use <- bench.after_all(fn() {
    ffi.env_unset("LYN_T_ORDER")
    ffi.rm_rf(dir)
    bench.clean()
  })
  ffi.env_set("LYN_T_ORDER", "process")
  env.load(dir <> "/.env") |> should.be_ok
  env.get("LYN_T_ORDER", "") |> should.equal("process")
  env.set_var("LYN_T_ORDER", "code")
  env.get("LYN_T_ORDER", "") |> should.equal("code")
  env.unset_var("LYN_T_ORDER")
  ffi.env_unset("LYN_T_ORDER")
  env.get("LYN_T_ORDER", "") |> should.equal("file")
}

/// An app whose `.env` can't be read would run with another database, or show Studio on a
/// server: it doesn't start, and says why.
pub fn a_file_that_cannot_be_read_test() {
  bench.clean()
  // (a folder: also root can't read it)
  let dir = bench.folder("env-closed", [#(".env/x", "")])
  use <- bench.after_all(fn() {
    ffi.rm_rf(dir)
    bench.clean()
  })
  let assert Error(why) = app.boot(app.create(dir))
  bench.contains(why, dir <> "/.env can't be read (")
  env.unset_var("APP_ENV")
  env.is_production() |> should.be_true
  ffi.rm_rf(dir <> "/.env")
  app.boot(app.create(dir)) |> should.be_ok
  env.is_production() |> should.be_false
}

/// A byte order mark, a letter that isn't UTF-8 or the line ends of another system change
/// no value and hide no name: APP_ENV in the first line would be lost, and the app would
/// run in development.
pub fn a_file_that_is_not_utf8_test() {
  bench.clean()
  let dir = bench.folder("env-latin", [])
  use <- bench.after_all(fn() {
    ffi.rm_rf(dir)
    bench.clean()
  })
  let load = fn(bytes) {
    env.reset()
    ffi.write_file_bin(dir <> "/.env", bytes) |> should.be_ok
    env.load_project(dir)
  }
  let has = fn(name, value) {
    #(name, env.get(name, "-")) |> should.equal(#(name, value))
  }
  load(<<
    0xEF, 0xBB, 0xBF, "APP_ENV=production\nUTF=Grüße\nNAME=M":utf8, 0xFC,
    "ller\n":utf8, "LAST=caf":utf8, 0xE9,
  >>)
  |> should.equal(Ok(Nil))
  has("APP_ENV", "production")
  has("UTF", "Grüße")
  has("NAME", "Müller")
  has("LAST", "café")
  // (0x85 is Windows' "…")
  load(<<"\texport\tA=1\rB=wait":utf8, 0x85, "\r\nC=\"\u{301}x\"":utf8>>)
  |> should.equal(Ok(Nil))
  has("A", "1")
  has("B", "wait\u{85}")
  has("C", "\u{301}x")
  let assert Error(why) =
    load(<<0xFF, 0xFE, "A\u{0}P\u{0}P\u{0}=\u{0}1\u{0}":utf8>>)
  bench.contains(why, "it is UTF-16: save it as UTF-8")
  env.is_production() |> should.be_true
}

pub fn values_that_are_secrets_test() {
  env.mask_value("api_token", "abc") |> should.equal("********")
  env.mask_value("API_TOKEN", "") |> should.equal("")
  env.mask_value("COLOR", "red") |> should.equal("red")
}

pub fn where_the_data_is_test() {
  bench.clean()
  let dir = bench.folder("data", [])
  let at = fn(folder) { folder |> should.equal(env.data_dir(dir)) }
  at(dir <> "/database")
  ffi.mkdir_p(dir <> "/data") |> should.be_ok
  at(dir <> "/data")
  ffi.mkdir_p(dir <> "/database/migrations") |> should.be_ok
  at(dir <> "/database")
  // the app's database counts, not the folder that a new migration made
  ffi.write_file_utf8(dir <> "/data/app.sqlite", "") |> should.be_ok
  at(dir <> "/data")
  ffi.write_file_utf8(dir <> "/database/app.sqlite", "") |> should.be_ok
  at(dir <> "/database")
  env.set_var("LYN_DATA_DIR", " /elsewhere ")
  at("/elsewhere")
  env.unset_var("LYN_DATA_DIR")
  ffi.rm_rf(dir)
}

pub fn keys_for_a_purpose_test() {
  bench.clean()
  let assert Ok(made_up) = env.key_for("a")
  env.key_for("a") |> should.equal(Ok(made_up))
  let assert Ok(other) = env.key_for("b")
  other |> should.not_equal(made_up)
  env.set_var("APP_KEY", "short")
  env.key_for("a") |> should.be_error
  env.set_var("APP_KEY", "0123456789abcdef0123456789abcdef-x")
  let assert Ok(own) = env.key_for("a")
  own |> should.not_equal(made_up)
  env.set_var("APP_KEY", "")
  env.set_var("APP_ENV", "production")
  env.key_for("a") |> should.be_error
  env.unset_var("APP_KEY")
  bench.clean()
}

// --- What a call may send ---

fn sent(text: String) -> http.Request {
  http.new_request("POST", "/", [], ffi.bin_from_utf8(text), "127.0.0.1")
}

pub fn a_body_is_an_object_test() {
  let empty = Ok(JObj([]))
  dev_json.body(sent("")) |> should.equal(empty)
  dev_json.body(sent(" \r\n")) |> should.equal(empty)
  dev_json.body(sent("{\"a\": 1}")) |> should.equal(Ok(JObj([#("a", JInt(1))])))
  list.each(
    [
      "[]",
      "null",
      "5",
      "\"a\"",
      "{",
      "{\"a\": 1",
      "a=1",
      string.repeat("[", 5000),
    ],
    fn(text) {
      dev_json.body(sent(text))
      |> should.equal(Error(Refused(400, "Send a JSON object")))
    },
  )
  dev_json.body(
    http.Request(..sent(""), body: <<"{\"a\":\"":utf8, 0xFF, "\"}":utf8>>),
  )
  |> should.be_error
}

/// Values of every type, for a field called "k".
fn values() -> List(#(String, JVal)) {
  [
    #("missing", JObj([])),
    #("null", JObj([#("k", JNull)])),
    #("empty", JObj([#("k", JStr(""))])),
    #("blank", JObj([#("k", JStr("  "))])),
    #("text", JObj([#("k", JStr(" a "))])),
    #("7", JObj([#("k", JInt(7))])),
    #("'7'", JObj([#("k", JStr("7"))])),
    #("0", JObj([#("k", JInt(0))])),
    #("1", JObj([#("k", JInt(1))])),
    #("-1", JObj([#("k", JInt(-1))])),
    #("1.5", JObj([#("k", JFloat(1.5))])),
    #("true", JObj([#("k", JBool(True))])),
    #("'true'", JObj([#("k", JStr("true"))])),
    #("false", JObj([#("k", JBool(False))])),
    #("list", JObj([#("k", JArr([JInt(1), JStr("2")]))])),
    #("bad list", JObj([#("k", JArr([JInt(1), JNull]))])),
    #("names", JObj([#("k", JArr([JStr("7x")]))])),
    #("object", JObj([#("k", JObj([]))])),
    #("2^63", JObj([#("k", JInt(9_223_372_036_854_775_808))])),
  ]
}

/// The names of the values that this reads as an answer, with the answers.
fn right(read: fn(JVal, String) -> Result(a, dev_json.Refused)) {
  list.filter_map(values(), fn(v) {
    case read(v.1, "k") {
      Ok(answer) -> Ok(#(v.0, answer))
      Error(Refused(status, message)) -> {
        // The field is named
        status |> should.equal(422)
        bench.contains(message, "\"k\" must")
        Error(Nil)
      }
    }
  })
}

pub fn a_field_of_the_wrong_type_is_never_converted_test() {
  right(dev_json.flag)
  |> should.equal([
    #("missing", False),
    #("null", False),
    #("empty", False),
    #("0", False),
    #("1", True),
    #("true", True),
    #("false", False),
  ])
  right(dev_json.trimmed)
  |> should.equal([
    #("missing", ""),
    #("null", ""),
    #("empty", ""),
    #("blank", ""),
    #("text", "a"),
    #("7", "7"),
    #("'7'", "7"),
    #("0", "0"),
    #("1", "1"),
    #("-1", "-1"),
    #("1.5", "1.5"),
    #("'true'", "true"),
    #("2^63", "9223372036854775808"),
  ])
  right(dev_json.id)
  |> should.equal([
    #("missing", JNull),
    #("null", JNull),
    #("empty", JNull),
    #("blank", JNull),
    #("text", JStr(" a ")),
    #("7", JInt(7)),
    #("'7'", JStr("7")),
    #("0", JInt(0)),
    #("1", JInt(1)),
    #("-1", JInt(-1)),
    #("'true'", JStr("true")),
    #("2^63", JInt(9_223_372_036_854_775_808)),
  ])
  right(dev_json.row_id)
  |> should.equal([
    #("missing", 0),
    #("null", 0),
    #("empty", 0),
    #("blank", 0),
    #("7", 7),
    #("'7'", 7),
    #("0", 0),
    #("1", 1),
  ])
  right(fn(body, key) { dev_json.number(body, key, 25, 1, 5) })
  |> should.equal([
    #("missing", 25),
    #("null", 25),
    #("7", 5),
    #("'7'", 5),
    #("0", 1),
    #("1", 1),
    #("-1", 1),
    #("2^63", 5),
  ])
  right(dev_json.texts)
  |> should.equal([
    #("missing", []),
    #("null", []),
    #("list", ["1", "2"]),
    #("names", ["7x"]),
  ])
  right(dev_json.row_ids)
  |> should.equal([#("missing", []), #("null", []), #("list", [1, 2])])
  dev_json.needed(JObj([#("k", JStr(" "))]), "k", 400, "Say k")
  |> should.equal(Error(Refused(400, "Say k")))
}

pub fn ids_are_compared_as_texts_test() {
  let same = fn(a, b) { dev_json.same_id(a, b) }
  [
    same(JInt(7), JStr("7")),
    same(JInt(9_007_199_254_740_993), JStr("9007199254740993")),
    same(JStr("7x"), JInt(7)),
    same(JNull, JNull),
    same(JBool(True), JInt(1)),
  ]
  |> should.equal([True, True, False, False, False])
}

pub fn a_number_that_javascript_would_round_is_a_text_test() {
  dev_json.cell(
    JObj([
      #("a", JInt(9_007_199_254_740_991)),
      #("b", JInt(9_007_199_254_740_992)),
      #("c", JArr([JInt(-9_007_199_254_740_992), JInt(-1), JNull])),
    ]),
  )
  |> should.equal(
    JObj([
      #("a", JInt(9_007_199_254_740_991)),
      #("b", JStr("9007199254740992")),
      #("c", JArr([JStr("-9007199254740992"), JInt(-1), JNull])),
    ]),
  )
  result.is_ok(dev_json.id_text(JFloat(1.0))) |> should.be_false
}
