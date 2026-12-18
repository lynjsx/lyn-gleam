//// Native BEAM Concurrent TCP HTTP/1.1 Server (`gen_tcp` multi-process accept loop).

import gleam/dynamic.{type Dynamic}
import lyn/ffi
import lyn/http.{type Request, type Response}

pub type ServerHandle {
  ServerHandle(raw: #(Dynamic, Int), host: String, port: Int)
}

pub fn start(
  host: String,
  port: Int,
  handler: fn(Request) -> Response,
) -> Result(ServerHandle, String) {
  let wire_handler = fn(raw_req: BitArray, peer_ip: String) -> BitArray {
    let res = case http.parse_raw_http(raw_req, peer_ip) {
      Ok(req) -> handler(req)
      Error(msg) -> http.response_text("Bad Request: " <> msg, 400)
    }
    http.serialize_http(res)
  }
  case ffi.http_listen(host, port, wire_handler) {
    Error(e) -> Error(e)
    Ok(#(pid, bound_port)) ->
      Ok(ServerHandle(raw: #(pid, bound_port), host: host, port: bound_port))
  }
}

pub fn stop(handle: ServerHandle) -> Nil {
  ffi.http_stop(handle.raw)
}

pub fn wait_forever() -> Nil {
  ffi.sleep_ms(60_000)
  wait_forever()
}
