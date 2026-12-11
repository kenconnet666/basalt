//*
std.jsonrpc：JSON-RPC 2.0（docs/std.md 第 6 节，第十三批）。只依赖 std.core，不认识 TCP / UDP：读写的是 io.Reader / io.Writer，
传输由用的人交进来（LSP 是标准输入输出加 Content-Length 的头，MCP 的 stdio 是一行一条）。
- framing：两种分帧（content_length、newline）
*//

pub import .framing;
