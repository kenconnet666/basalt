//*
std.lsp：写语言服务器（docs/std.md 第 6 节，第十三批）。靠 std.jsonrpc（分帧、分发、取消），不认识 TCP / UDP。
- protocol：协议的类型，tools/gen/lsp.py 照 LSP 3.18 的 metaModel.json 生成（不手改）
- documents：文档表（增量同步、位置按协商的编码换成字节偏移）、文件的 URI 和路径互换
- service：结构体的方法直接当请求的回答（serve_stdio），平常用它
- client：另一头：起一个服务器进程，当它的编辑器
- test_client：测试用的编辑器那一头（TestClient）
- server：服务器的骨架（生命周期、能力协商、文档表），别的交给 Handler
*//

pub import .protocol;
pub import .documents.{Documents, Encoding, Text, Snapshot, uri_to_path, path_to_uri};
pub import .server.{Server, Handler, json_options};
pub import .service.{Service, Token, serve_stdio};
pub import .test_client.{TestClient};
pub import .client.{Client, ClientOptions, Listener};
