// basalt.ide：语言服务器、MCP、调试适配器、补全、跳转这些给编辑器的。别的包经这里 import（basalt.ide.<模块>）

pub import .analysis;
pub import .completion;
pub import .dependents;
pub import .dump;
pub import .servers.dap;
pub import .lang_docs;
pub import .naming;
pub import .servers.lsp;
pub import .servers.mcp;
pub import .servers.mcp_debug;
pub import .queries;
pub import .structure;
