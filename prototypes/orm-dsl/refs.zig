// 生成的，不要手改：zig run --dep schema -Mroot=refgen.zig -Mschema=schema.zig -- refs.zig schema.zig
const chain = @import("chain.zig");
const orm = @import("orm.zig");
const schema = @import("schema.zig");

/// 根上的 Company 引用
pub const company: Company("", "", false) = .{};

/// Company（t_company）
pub fn Company(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        id: chain.Col(scope, path, "id", chain.NullableIf(nullable, @FieldType(schema.Company, "id"))) = .{},
        name: chain.Col(scope, path, "name", chain.NullableIf(nullable, @FieldType(schema.Company, "name"))) = .{},
        city: chain.Col(scope, path, "city", chain.NullableIf(nullable, @FieldType(schema.Company, "city"))) = .{},
        /// 一对多 → User
        pub fn users(_: @This()) chain.ManyOf(schema.Company, schema.User, scope, path, "users", User(chain.innerScope(scope, path, "users"), "", false)) {
            return .empty;
        }
    };
}

/// 根上的 User 引用
pub const user: User("", "", false) = .{};

/// User（t_user）
pub fn User(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        id: chain.Col(scope, path, "id", chain.NullableIf(nullable, @FieldType(schema.User, "id"))) = .{},
        name: chain.Col(scope, path, "name", chain.NullableIf(nullable, @FieldType(schema.User, "name"))) = .{},
        age: chain.Col(scope, path, "age", chain.NullableIf(nullable, @FieldType(schema.User, "age"))) = .{},
        company_id: chain.Col(scope, path, "company_id", chain.NullableIf(nullable, @FieldType(schema.User, "company_id"))) = .{},
        created_at: chain.Col(scope, path, "created_at", chain.NullableIf(nullable, @FieldType(schema.User, "created_at"))) = .{},
        /// 多对一 → Company
        pub fn company(_: @This()) Company(scope, orm.joinPath(path, "company"), true) {
            return .{};
        }
        /// 一对多 → Post
        pub fn posts(_: @This()) chain.ManyOf(schema.User, schema.Post, scope, path, "posts", Post(chain.innerScope(scope, path, "posts"), "", false)) {
            return .empty;
        }
    };
}

/// 根上的 Post 引用
pub const post: Post("", "", false) = .{};

/// Post（t_post）
pub fn Post(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        id: chain.Col(scope, path, "id", chain.NullableIf(nullable, @FieldType(schema.Post, "id"))) = .{},
        user_id: chain.Col(scope, path, "user_id", chain.NullableIf(nullable, @FieldType(schema.Post, "user_id"))) = .{},
        title: chain.Col(scope, path, "title", chain.NullableIf(nullable, @FieldType(schema.Post, "title"))) = .{},
        score: chain.Col(scope, path, "score", chain.NullableIf(nullable, @FieldType(schema.Post, "score"))) = .{},
        /// 多对一 → User
        pub fn user(_: @This()) User(scope, orm.joinPath(path, "user"), nullable) {
            return .{};
        }
        /// 一对多 → Comment
        pub fn comments(_: @This()) chain.ManyOf(schema.Post, schema.Comment, scope, path, "comments", Comment(chain.innerScope(scope, path, "comments"), "", false)) {
            return .empty;
        }
    };
}

/// 根上的 Comment 引用
pub const comment: Comment("", "", false) = .{};

/// Comment（t_comment）
pub fn Comment(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        id: chain.Col(scope, path, "id", chain.NullableIf(nullable, @FieldType(schema.Comment, "id"))) = .{},
        post_id: chain.Col(scope, path, "post_id", chain.NullableIf(nullable, @FieldType(schema.Comment, "post_id"))) = .{},
        body: chain.Col(scope, path, "body", chain.NullableIf(nullable, @FieldType(schema.Comment, "body"))) = .{},
        /// 多对一 → Post
        pub fn post(_: @This()) Post(scope, orm.joinPath(path, "post"), nullable) {
            return .{};
        }
    };
}
