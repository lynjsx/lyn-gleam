//// Takes secrets out of the messages that Studio and the Admin Console show or keep: what
//// is between `scheme://` and the last `@` of an address, `user:password` before an `@`,
//// the values of `password=` and the like, and those of the secret settings of `.env`.
//// The one place that does it, for errors and refusals, before they are cut.

pub const dots = "••••••••"

/// A message without its secrets, at most 1,000 characters of it.
@external(erlang, "lyn_mask_ffi", "message")
pub fn message(text: String) -> String

/// As `message`, whole: for the errors of jobs.
@external(erlang, "lyn_mask_ffi", "secrets")
pub fn secrets(text: String) -> String

/// Only addresses with a scheme, a user and a password: for texts that aren't messages,
/// such as headers and pages, where `mailto:ann@x.example` stays.
@external(erlang, "lyn_mask_ffi", "urls")
pub fn urls(text: String) -> String

/// At most this many characters of a text, then `…` when there was more.
@external(erlang, "lyn_mask_ffi", "cut")
pub fn cut(text: String, characters: Int) -> String

/// The start of a text of any size and any bytes: valid UTF-8, at most this many bytes of
/// it, then `…` when there was more (`True`). The rest is never looked at.
@external(erlang, "lyn_mask_ffi", "start")
pub fn start(text: String, bytes: Int) -> #(String, Bool)

/// As `start`, without the mark.
@external(erlang, "lyn_mask_ffi", "head")
pub fn head(text: String, bytes: Int) -> String

/// As `cut`, with another mark.
@external(erlang, "lyn_mask_ffi", "cut")
pub fn cut_with(text: String, characters: Int, mark: String) -> String

/// Bytes that aren't UTF-8 are replaced, each by the replacement character.
@external(erlang, "lyn_mask_ffi", "utf8")
pub fn utf8(text: String) -> String
