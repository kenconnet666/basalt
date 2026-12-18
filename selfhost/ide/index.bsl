// basalt.ide：语言服务器、MCP、调试适配器、补全、跳转这些给编辑器的。别的包经这里 import（basalt.ide.<模块>）

pub import .analysis;
pub import .completion;
pub import .dap;
pub import .lang_docs;
pub import .lsp;
pub import .mcp;
pub import .mcp_debug;
pub import .queries;
pub import .structure;
