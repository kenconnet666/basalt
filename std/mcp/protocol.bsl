//*
MCP 服务器用到的协议类型（照 modelcontextprotocol 的 schema/2026-07-28/schema.ts，只取服务器这边要的；手写：MCP 的类型少、规格是 TypeScript，
没有 LSP 那样的机读模型）。读写用 mcp.json_options（camelCase、null 的可选字段不写）；字段 type_ 写成键 "type"，_meta 照原样。
*//

import std.core.json;

// 认的协议版本，新的在前：2026-07-28 起每个请求在 _meta 里带版本和能力（没有握手），2025-11-25、2025-06-18 是带 initialize 握手的旧版
pub const versions = [_][]const u8{ "2026-07-28", "2025-11-25", "2025-06-18" };
pub const latest: []const u8 = versions[0];

// _meta 里的键（2026-07-28）
pub const meta_version: []const u8 = "io.modelcontextprotocol/protocolVersion";
pub const meta_client_capabilities: []const u8 = "io.modelcontextprotocol/clientCapabilities";

// 错误码（JSON-RPC 的之外 MCP 加的）
pub const unsupported_version: i64 = -32022;
pub const resource_not_found: i64 = -32002;

pub const Implementation = struct {
    name: []const u8,
    title: ?[]const u8 = null,
    version: []const u8,
};

// ---------------------------------------------------------------- 能力和握手

pub const ListChanged = struct {
    list_changed: ?bool = null,
};

pub const ResourcesCapability = struct {
    subscribe: ?bool = null,
    list_changed: ?bool = null,
};

pub const ServerCapabilities = struct {
    tools: ?ListChanged = null,
    resources: ?ResourcesCapability = null,
    prompts: ?ListChanged = null,
};

// 旧版的 initialize
pub const InitializeParams = struct {
    protocol_version: []const u8,
    client_info: ?Implementation = null,
};

pub const InitializeResult = struct {
    protocol_version: []const u8,
    capabilities: ServerCapabilities,
    server_info: Implementation,
    instructions: ?[]const u8 = null,
};

// 2026-07-28 的 server/discover
pub const DiscoverResult = struct {
    supported_versions: []const []const u8,
    capabilities: ServerCapabilities,
    instructions: ?[]const u8 = null,
};

// 请求的参数里都可能带的 _meta（版本、客户端的能力……）
pub const RequestMeta = struct {
    _meta: ?json.Value = null,
};

// ---------------------------------------------------------------- 内容

// 工具调用的结果（CallToolResult 的 JSON）：第一段内容的文字（没有是空的）、是不是出错（isError）——客户端、测试读结果用
pub fn result_text(v: json.Value) []const u8 {
    const content = v.get("content");
    if (content == null) return "";
    if (content != .array or content.array.len == 0) return "";
    const t = content.array[0].get("text");
    if (t == null) return "";
    return if (t == .string) t.string else "";
}

pub fn result_is_error(v: json.Value) bool {
    const e = v.get("isError");
    if (e == null) return false;
    return e == .boolean and e.boolean;
}

pub const TextContent = struct {
    type_: []const u8 = "text",
    text: []const u8,
};

pub const ImageContent = struct {
    type_: []const u8 = "image",
    data: []const u8, // base64
    mime_type: []const u8,
};

// 内容块（联合只写载荷，载荷自己带 "type"）
pub const ContentBlock = union(enum) {
    text: TextContent,
    image: ImageContent,
};

// ---------------------------------------------------------------- 工具

pub const ToolAnnotations = struct {
    title: ?[]const u8 = null,
    read_only_hint: ?bool = null,
    destructive_hint: ?bool = null,
    idempotent_hint: ?bool = null,
    open_world_hint: ?bool = null,
};

pub const Tool = struct {
    name: []const u8,
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    input_schema: json.Raw, // JSON Schema，type 是 "object"
    output_schema: ?json.Raw = null,
    annotations: ?ToolAnnotations = null,
};

pub const ListToolsResult = struct {
    tools: []const Tool,
};

pub const CallToolParams = struct {
    name: []const u8,
    arguments: ?json.Raw = null,
};

pub const CallToolResult = struct {
    content: []const ContentBlock,
    structured_content: ?json.Raw = null,
    is_error: ?bool = null,
};

// ---------------------------------------------------------------- 资源

pub const Resource = struct {
    uri: []const u8,
    name: []const u8,
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    mime_type: ?[]const u8 = null,
};

pub const ListResourcesResult = struct {
    resources: []const Resource,
};

pub const ReadResourceParams = struct {
    uri: []const u8,
};

pub const ResourceContents = struct {
    uri: []const u8,
    mime_type: ?[]const u8 = null,
    text: ?[]const u8 = null,
    blob: ?[]const u8 = null, // base64
};

pub const ReadResourceResult = struct {
    contents: []const ResourceContents,
};

// ---------------------------------------------------------------- 提示

pub const PromptArgument = struct {
    name: []const u8,
    description: ?[]const u8 = null,
    required: ?bool = null,
};

pub const Prompt = struct {
    name: []const u8,
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    arguments: ?[]const PromptArgument = null,
};

pub const ListPromptsResult = struct {
    prompts: []const Prompt,
};

pub const GetPromptParams = struct {
    name: []const u8,
    arguments: ?json.Value = null, // 名字 → 字符串
};

pub const PromptMessage = struct {
    role: []const u8, // "user" / "assistant"
    content: ContentBlock,
};

pub const GetPromptResult = struct {
    description: ?[]const u8 = null,
    messages: []const PromptMessage,
};

// 对面取消请求（notifications/cancelled）
pub const CancelledParams = struct {
    request_id: json.Raw,
    reason: ?[]const u8 = null,
};
