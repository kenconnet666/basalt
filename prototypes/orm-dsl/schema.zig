//! 实验共用的实体：普通的 Zig 结构体就是一行，表名、关系等元数据写成声明。
//! 互相引用的关系（User ↔ Company）直接写：Zig 的声明是懒分析的，不会像 TS 那样循环推导出错。

const orm = @import("orm.zig");

pub const Company = struct {
    id: i64,
    name: []const u8,
    city: ?[]const u8,

    pub const table = "t_company";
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
    };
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
