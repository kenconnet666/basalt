//*
std.jsonrpc：JSON-RPC 2.0（docs/std.md 第 6 节，第十三批）。只依赖 std.core，不认识 TCP / UDP：读写的是 io.Reader / io.Writer，
传输由用的人交进来（LSP 是标准输入输出加 Content-Length 的头，MCP 的 stdio 是一行一条）。
- framing：两种分帧（content_length、newline）
- endpoint：一端（分发、回复、取消、往对面发请求和通知），类型和错误码都转出来
*//

pub import .framing;
pub import .endpoint.{
    Endpoint, Handler, Message, Request, Reply, RemoteError, parse_error, invalid_request, method_not_found,
    invalid_params, internal_error, request_cancelled
};
