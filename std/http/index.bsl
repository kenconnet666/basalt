//*
HTTP/1.1（docs/std.md 第 6 节）：头的解析和写出、正文的分帧（Content-Length、分块）、一个连接上的服务器、客户端。
只收 io.Reader / io.Writer 的字节流：套接字用 io.stream(s, fs) 包一下；HTTPS 等 std.tls。
*//

pub import .head.{
    Method, Version, Header, Encoding, Head, parse_request, parse_response, reason, http_date, method_name
};
pub import .body.{Input, Framing, BodyReader, BodyWriter};
pub import .server.{Server, Request, Params, Options};
pub import .events.{Event, EventReader, EventWriter};
pub import .files.{mime_type};
pub import .forms.{Cookie, Part, Parts, SameSite, Upload};
pub import .serve.{ServeOptions, serve, serve_on};
pub import .send.{DiskFile, Form};
pub import .jar.{Jar, Kept};
pub import .local.{LocalServer, Answer, with_server}; // 测自己的服务
pub import .client.{Client, Response, FetchOptions, Url, parse_url, join_url, Pool};
pub import .websocket.{WebSocket, Message, accept_key};
pub import .websocket;
