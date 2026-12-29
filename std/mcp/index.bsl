//*
std.mcp：写 MCP 服务器（docs/std.md 第 6 节，第十三批）。靠 std.jsonrpc（一行一条的分帧、分发、取消），不认识 TCP / UDP。
- protocol：服务器用到的协议类型（照 2026-07-28 的 schema.ts 手写的一部分）
- tools：结构体的方法直接当工具（@mcp.Tool、serve_stdio），平常用它
- server：服务器（两代协议都认：2026-07-28 的每个请求带版本、旧版的 initialize 握手），工具、资源、提示交给 Handler
*//

pub import .protocol;
pub import .server.{Server, Handler, Call, json_options};
pub import .tools.{Tool, Toolbox, serve_stdio};
