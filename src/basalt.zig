//! basalt：Zig 写的后端服务器和 ORM。应用 `@import("basalt")` 用的入口。

pub const orm = @import("orm/orm.zig");
pub const chain = @import("orm/chain.zig");
pub const sql = @import("orm/sql.zig");
pub const postgres = @import("orm/postgres.zig");
/// 强类型的 JSON（不带注释的就是标准 JSON）：按类型严格解码、写回、从类型生成 JSON Schema
pub const jsonc = @import("jsonc.zig");
pub const typed = @import("typed.zig");

/// HTTP：服务器（std.http.Server + std.Io）、路由（编译期路由表、中间件、参数注入）、响应（problem+json）
pub const http = struct {
    const server = @import("http/server.zig");
    const router = @import("http/router.zig");
    const response = @import("http/response.zig");

    pub const serve = server.serve;
    pub const Options = server.Options;
    pub const Request = server.Request;
    pub const Handler = server.Handler;
    pub const Router = router.Router;
    pub const Path = router.Path;
    pub const Query = router.Query;
    pub const Json = router.Json;
    pub const Response = response.Response;
    pub const Created = response.Created;
    pub const NoContent = response.NoContent;
    pub const problem = response.problem;
    pub const json = response.json;
};

/// 测试和示例共用的实体与生成的引用（自己定的：refgen 生成的引用按相对路径 import，
/// 示例暂时借用这里的 Folder / Note；做成给 zig-world 用的包时再给示例单独的实体）
pub const schema = @import("orm/schema.zig");
pub const refs = @import("orm/refs.zig");
