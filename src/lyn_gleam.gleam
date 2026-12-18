//// Lyn-Gleam Framework Entrypoint (`lyn_gleam`)
//// Full-Stack Reactive Web Framework for Gleam on BEAM (`.lyngl`).

import lyn/cli
import lyn/ffi

pub fn main() -> Nil {
  let code = cli.run(ffi.cli_args())
  case code == 0 {
    True -> Nil
    False -> ffi.halt_code(code)
  }
}
