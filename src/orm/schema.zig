//! 实验共用的实体：普通的 Zig 结构体就是一行，表名、关系等元数据写成声明。
//! 互相引用的关系（User ↔ Company）直接写：Zig 的声明是懒分析的，不会像 TS 那样循环推导出错。

const orm = @import("orm.zig");
const chain = @import("chain.zig");
/// data_scope 的条件用生成的引用写（两个文件互相 import，Zig 允许）
const refs = @import("refs.zig");

pub const Company = struct {
    id: i64,
    name: []const u8,
    city: ?[]const u8,

    pub const table = "t_company";
    pub const unique = .{.{.name}};
    pub const relations = .{
        .users = orm.many(User, .id, .company_id),
    };
};

pub const User = struct {
    id: i64,
    name: []const u8,
    age: ?i32,
    company_id: ?i64,
    created_at: i64,

    pub const table = "t_user";
    pub const relations = .{
        .company = orm.one(Company, .company_id, .id),
        .posts = orm.many(Post, .id, .user_id),
        .roles = orm.manyToMany(Role, .{ .through = UserRole, .from = .id, .through_from = .user_id, .through_to = .role_id, .to = .id }),
    };
};

/// 多对多：User ↔ Role，中间表 UserRole
pub const Role = struct {
    id: i64,
    name: []const u8,

    pub const table = "t_role";
    pub const relations = .{
        .users = orm.manyToMany(User, .{ .through = UserRole, .from = .id, .through_from = .role_id, .through_to = .user_id, .to = .id }),
    };
};

pub const UserRole = struct {
    user_id: i64,
    role_id: i64,

    pub const table = "t_user_role";
    /// 复合主键
    pub const primary_key = .{ .user_id, .role_id };
};

pub const Post = struct {
    id: i64,
    user_id: i64,
    title: []const u8,
    score: i32,

    pub const table = "t_post";
    pub const relations = .{
        .user = orm.one(User, .user_id, .id),
        .comments = orm.many(Comment, .id, .post_id),
    };
};

/// 软删除：声明 soft_delete 以后，这张表出现的地方（根表、JOIN 的 ON、子查询、toList 的第二条查询）都加上 `deleted_at IS NULL`
pub const Article = struct {
    id: i64,
    title: []const u8,
    author_id: i64,
    deleted_at: ?i64,

    pub const table = "t_article";
    pub const soft_delete = "deleted_at";
    pub const relations = .{
        .author = orm.one(User, .author_id, .id),
        .replies = orm.many(Reply, .id, .article_id),
    };
};

pub const Reply = struct {
    id: i64,
    article_id: i64,
    body: []const u8,
    deleted_at: ?i64,

    pub const table = "t_reply";
    pub const soft_delete = "deleted_at";
    pub const relations = .{
        .article = orm.one(Article, .article_id, .id),
    };
};

/// 租户：读、改、删都按执行器上下文里的 tenant_id 过滤，insert 时从上下文填
pub const Folder = struct {
    id: i64,
    tenant_id: i64,
    name: []const u8,

    pub const table = "t_folder";
    pub const tenant = .tenant_id;
    /// 同一个租户里文件夹不重名
    pub const unique = .{.{ .tenant_id, .name }};
    pub const relations = .{
        .notes = orm.many(Note, .id, .folder_id),
    };
};

/// 租户 + 乐观锁 + 写入时自动填列 + 软删除
pub const Note = struct {
    id: i64,
    tenant_id: i64,
    folder_id: i64,
    title: []const u8,
    version: i64,
    token: []const u8,
    created_by: i64,
    created_at: i64,
    updated_at: ?i64,
    deleted_at: ?i64,

    pub const table = "t_note";
    pub const tenant = .tenant_id;
    pub const optimistic_lock = .version;
    pub const soft_delete = "deleted_at";
    pub const on_insert = .{ .created_by = orm.ctx(.user_id), .created_at = orm.now, .token = newToken };
    pub const on_update = .{ .updated_at = orm.now };
    pub const relations = .{
        .folder = orm.one(Folder, .folder_id, .id),
    };

    /// 自动填的函数可以收执行器的上下文
    fn newToken(ctx: anytype) []const u8 {
        return if (ctx.user_id == 42) "tok-42" else "tok";
    }
};

/// 树形：parent_id 指向上级（顶层是 null）。descendantsOf / ancestorsOf 用 WITH RECURSIVE 取下级 / 上级
pub const Dept = struct {
    id: i64,
    parent_id: ?i64,
    name: []const u8,

    pub const table = "t_dept";
    pub const tree = .{ .parent = .parent_id };
    pub const relations = .{
        .parent = orm.one(Dept, .parent_id, .id),
        .children = orm.many(Dept, .id, .parent_id),
    };
};

/// 数据权限：看得到自己的和公开的文档，改、删只能动自己的（当前用户来自执行器的上下文）
pub const Doc = struct {
    id: i64,
    owner_id: i64,
    title: []const u8,
    public: bool,

    pub const table = "t_doc";
    pub const data_scope = .{
        .select = .{chain.or_(.{ refs.doc_self.owner_id.eq(chain.ctxValue(.user_id)), refs.doc_self.public.eq(true) })},
        .update = .{refs.doc_self.owner_id.eq(chain.ctxValue(.user_id))},
        .delete = .{refs.doc_self.owner_id.eq(chain.ctxValue(.user_id))},
    };
};

/// 审计记录：执行器上下文的 onWrite 钩子在同一个事务里写进来
pub const AuditEntry = struct {
    id: i64,
    user_id: i64,
    action: []const u8,
    table_name: []const u8,
    affected: i64,

    pub const table = "t_audit";
};

pub const Comment = struct {
    id: i64,
    post_id: i64,
    body: []const u8,

    pub const table = "t_comment";
    pub const column_names = .{ .body = "content" };
    pub const relations = .{
        .post = orm.one(Post, .post_id, .id),
    };
};

test "建表语句（zig build test-sql 先建这些表）" {
    const std = @import("std");
    const ddl = @import("ddl.zig");
    const testing = @import("testing.zig");
    try std.testing.expectEqualStrings("CREATE TABLE IF NOT EXISTS t_user (id bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY, name text NOT NULL," ++
        " age integer, company_id bigint, created_at bigint NOT NULL)", ddl.createTable(User, .postgres));
    try std.testing.expectEqualStrings("CREATE TABLE IF NOT EXISTS t_company (id bigint AUTO_INCREMENT PRIMARY KEY, name varchar(255) NOT NULL," ++
        " city varchar(255), UNIQUE (name))", ddl.createTable(Company, .mysql));
    inline for (@typeInfo(@This()).@"struct".decl_names) |name| {
        const E = @field(@This(), name);
        if (@TypeOf(E) == type and @hasDecl(E, "table")) inline for (.{ .postgres, .mysql }) |d| {
            testing.logSql(@tagName(d) ++ "-ddl", ddl.createTable(E, d));
        };
    }
}
