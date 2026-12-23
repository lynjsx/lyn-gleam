//// What Studio keeps itself for its Activity tab, in development only: the last mails and
//// the last run of each scheduled task. In files in the cache folder
//// (`.lyn-cache/studio`), because mail is mostly sent by `lyngl queue:work`, and tasks
//// run in `lyngl schedule:work`: other processes than the server.
////
//// The dev server turns it on for its computer, and each request that Studio answers
//// keeps it on for 24 hours. Nothing is kept in production, in a test run, or where that
//// time is over. Keeping never changes what the app does: when it fails, nobody notices.

import gleam/dynamic.{type Dynamic}
import gleam/option.{type Option}
import lyn/config
import lyn/env
import lyn/json.{type JVal}

/// Studio's folder of a project.
pub fn dir(cfg: config.ProjectConfig) -> String {
  config.resolve(cfg.root_dir, cfg.cache_dir) <> "/studio"
}

@external(erlang, "lyn_activity_ffi", "keep_in")
fn keep_in_dir(dir: String, production: Bool) -> Nil

@external(erlang, "lyn_activity_ffi", "start")
fn start_dir(dir: String, production: Bool) -> Nil

@external(erlang, "lyn_activity_ffi", "renew")
fn renew_dir(dir: String, production: Bool) -> Nil

/// This program, a server or one of `lyngl`'s commands, keeps the project's mails and
/// runs as long as Studio is in use.
pub fn keep_in(cfg: config.ProjectConfig) -> Nil {
  keep_in_dir(dir(cfg), env.is_production())
}

/// A server with Studio starts.
pub fn start(cfg: config.ProjectConfig) -> Nil {
  start_dir(dir(cfg), env.is_production())
}

/// Studio answers a request.
pub fn renew(cfg: config.ProjectConfig) -> Nil {
  renew_dir(dir(cfg), env.is_production())
}

/// Keeps a mail that was handed to a transport (`smtp`, `log`, `memory`, `none`), with why
/// it wasn't sent ("" when it was) and the message as it was sent, for its headers.
@external(erlang, "lyn_activity_ffi", "add_mail")
pub fn add_mail(
  from: String,
  to: String,
  subject: String,
  text: String,
  transport: String,
  error: String,
  message: String,
) -> Nil

/// The kept mails, newest first.
@external(erlang, "lyn_activity_ffi", "mails")
pub fn mails(dir: String) -> List(JVal)

@external(erlang, "lyn_activity_ffi", "mail")
pub fn mail(dir: String, id: String) -> Result(JVal, Nil)

@external(erlang, "lyn_activity_ffi", "clear_mails")
pub fn clear_mails(dir: String) -> Nil

/// Notes that a scheduled task starts; `run_ended` takes the answer.
@external(erlang, "lyn_activity_ffi", "run_started")
pub fn run_started(name: String) -> Dynamic

/// How it ended, and the names of all tasks there are: others are forgotten.
@external(erlang, "lyn_activity_ffi", "run_ended")
pub fn run_ended(
  run: Dynamic,
  ran: Bool,
  duration_ms: Option(Float),
  error: String,
  names: List(String),
) -> Nil

/// Whether each of these tasks runs now, and its last run.
@external(erlang, "lyn_activity_ffi", "runs")
pub fn runs(dir: String, names: List(String)) -> List(#(JVal, JVal))

/// Whether this computer can tell which tasks run: a small C program holds the locks
/// (see docs/studio.md).
@external(erlang, "lyn_activity_ffi", "tells_runs")
pub fn tells_runs() -> Bool

/// For tests: with True, a test run keeps mails and runs as the app does.
@external(erlang, "lyn_activity_ffi", "for_test")
pub fn for_test(keep: Bool) -> Nil
