// 生成的，不要手改：实体变了跑 zig build gen-refs
const chain = @import("chain.zig");
const orm = @import("orm.zig");
const schema = @import("schema.zig");

/// 根上的 Company 引用
pub const company: Company("", "", false) = .{};
/// Company 自己这张表：data_scope、关系的条件里指目标表
pub const company_self: Company(chain.self_scope, "", false) = .{};
/// 声明关系的 Company：manyOn / oneOn 的条件里用
pub const company_owner: Company(chain.owner_scope, "", false) = .{};

/// Company（t_company）
pub fn Company(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.Company;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.company.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) Company(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i64, nullable) = .{},
        name: chain.TextCol(scope, path, "name", []const u8, nullable) = .{},
        city: chain.TextCol(scope, path, "city", ?[]const u8, nullable) = .{},
        /// 一对多 → User
        pub fn users(_: @This()) chain.ManyOf(schema.Company, schema.User, scope, path, "users", User(chain.innerScope(scope, path, "users"), "", false)) {
            return .empty;
        }
    };
}

/// 根上的 User 引用
pub const user: User("", "", false) = .{};
/// User 自己这张表：data_scope、关系的条件里指目标表
pub const user_self: User(chain.self_scope, "", false) = .{};
/// 声明关系的 User：manyOn / oneOn 的条件里用
pub const user_owner: User(chain.owner_scope, "", false) = .{};

/// User（t_user）
pub fn User(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.User;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.user.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) User(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i64, nullable) = .{},
        name: chain.TextCol(scope, path, "name", []const u8, nullable) = .{},
        age: chain.NumCol(scope, path, "age", ?i32, nullable) = .{},
        company_id: chain.NumCol(scope, path, "company_id", ?i64, nullable) = .{},
        created_at: chain.NumCol(scope, path, "created_at", i64, nullable) = .{},
        /// 多对一 → Company
        pub fn company(_: @This()) Company(scope, orm.joinPath(path, "company"), true) {
            return .{};
        }
        /// 一对多 → Post
        pub fn posts(_: @This()) chain.ManyOf(schema.User, schema.Post, scope, path, "posts", Post(chain.innerScope(scope, path, "posts"), "", false)) {
            return .empty;
        }
        /// 多对多 → Role
        pub fn roles(_: @This()) chain.ManyOf(schema.User, schema.Role, scope, path, "roles", Role(chain.innerScope(scope, path, "roles"), "", false)) {
            return .empty;
        }
    };
}

/// 根上的 Role 引用
pub const role: Role("", "", false) = .{};
/// Role 自己这张表：data_scope、关系的条件里指目标表
pub const role_self: Role(chain.self_scope, "", false) = .{};
/// 声明关系的 Role：manyOn / oneOn 的条件里用
pub const role_owner: Role(chain.owner_scope, "", false) = .{};

/// Role（t_role）
pub fn Role(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.Role;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.role.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) Role(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i64, nullable) = .{},
        name: chain.TextCol(scope, path, "name", []const u8, nullable) = .{},
        /// 多对多 → User
        pub fn users(_: @This()) chain.ManyOf(schema.Role, schema.User, scope, path, "users", User(chain.innerScope(scope, path, "users"), "", false)) {
            return .empty;
        }
    };
}

/// 根上的 UserRole 引用
pub const user_role: UserRole("", "", false) = .{};
/// UserRole 自己这张表：data_scope、关系的条件里指目标表
pub const user_role_self: UserRole(chain.self_scope, "", false) = .{};
/// 声明关系的 UserRole：manyOn / oneOn 的条件里用
pub const user_role_owner: UserRole(chain.owner_scope, "", false) = .{};

/// UserRole（t_user_role）
pub fn UserRole(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.UserRole;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.user_role.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) UserRole(alias, "", false) {
            return .{};
        }
        user_id: chain.NumCol(scope, path, "user_id", i64, nullable) = .{},
        role_id: chain.NumCol(scope, path, "role_id", i64, nullable) = .{},
    };
}

/// 根上的 Post 引用
pub const post: Post("", "", false) = .{};
/// Post 自己这张表：data_scope、关系的条件里指目标表
pub const post_self: Post(chain.self_scope, "", false) = .{};
/// 声明关系的 Post：manyOn / oneOn 的条件里用
pub const post_owner: Post(chain.owner_scope, "", false) = .{};

/// Post（t_post）
pub fn Post(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.Post;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.post.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) Post(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i64, nullable) = .{},
        user_id: chain.NumCol(scope, path, "user_id", i64, nullable) = .{},
        title: chain.TextCol(scope, path, "title", []const u8, nullable) = .{},
        score: chain.NumCol(scope, path, "score", i32, nullable) = .{},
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

/// 根上的 Article 引用
pub const article: Article("", "", false) = .{};
/// Article 自己这张表：data_scope、关系的条件里指目标表
pub const article_self: Article(chain.self_scope, "", false) = .{};
/// 声明关系的 Article：manyOn / oneOn 的条件里用
pub const article_owner: Article(chain.owner_scope, "", false) = .{};

/// Article（t_article）
pub fn Article(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.Article;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.article.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) Article(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i64, nullable) = .{},
        title: chain.TextCol(scope, path, "title", []const u8, nullable) = .{},
        author_id: chain.NumCol(scope, path, "author_id", i64, nullable) = .{},
        deleted_at: chain.NumCol(scope, path, "deleted_at", ?i64, nullable) = .{},
        /// 多对一 → User
        pub fn author(_: @This()) User(scope, orm.joinPath(path, "author"), nullable) {
            return .{};
        }
        /// 一对多 → Reply
        pub fn replies(_: @This()) chain.ManyOf(schema.Article, schema.Reply, scope, path, "replies", Reply(chain.innerScope(scope, path, "replies"), "", false)) {
            return .empty;
        }
    };
}

/// 根上的 Reply 引用
pub const reply: Reply("", "", false) = .{};
/// Reply 自己这张表：data_scope、关系的条件里指目标表
pub const reply_self: Reply(chain.self_scope, "", false) = .{};
/// 声明关系的 Reply：manyOn / oneOn 的条件里用
pub const reply_owner: Reply(chain.owner_scope, "", false) = .{};

/// Reply（t_reply）
pub fn Reply(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.Reply;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.reply.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) Reply(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i64, nullable) = .{},
        article_id: chain.NumCol(scope, path, "article_id", i64, nullable) = .{},
        body: chain.TextCol(scope, path, "body", []const u8, nullable) = .{},
        deleted_at: chain.NumCol(scope, path, "deleted_at", ?i64, nullable) = .{},
        /// 多对一 → Article
        pub fn article(_: @This()) Article(scope, orm.joinPath(path, "article"), nullable) {
            return .{};
        }
    };
}

/// 根上的 Folder 引用
pub const folder: Folder("", "", false) = .{};
/// Folder 自己这张表：data_scope、关系的条件里指目标表
pub const folder_self: Folder(chain.self_scope, "", false) = .{};
/// 声明关系的 Folder：manyOn / oneOn 的条件里用
pub const folder_owner: Folder(chain.owner_scope, "", false) = .{};

/// Folder（t_folder）
pub fn Folder(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.Folder;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.folder.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) Folder(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i64, nullable) = .{},
        tenant_id: chain.NumCol(scope, path, "tenant_id", i64, nullable) = .{},
        name: chain.TextCol(scope, path, "name", []const u8, nullable) = .{},
        /// 一对多 → Note
        pub fn notes(_: @This()) chain.ManyOf(schema.Folder, schema.Note, scope, path, "notes", Note(chain.innerScope(scope, path, "notes"), "", false)) {
            return .empty;
        }
    };
}

/// 根上的 Note 引用
pub const note: Note("", "", false) = .{};
/// Note 自己这张表：data_scope、关系的条件里指目标表
pub const note_self: Note(chain.self_scope, "", false) = .{};
/// 声明关系的 Note：manyOn / oneOn 的条件里用
pub const note_owner: Note(chain.owner_scope, "", false) = .{};

/// Note（t_note）
pub fn Note(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.Note;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.note.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) Note(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i64, nullable) = .{},
        tenant_id: chain.NumCol(scope, path, "tenant_id", i64, nullable) = .{},
        folder_id: chain.NumCol(scope, path, "folder_id", i64, nullable) = .{},
        title: chain.TextCol(scope, path, "title", []const u8, nullable) = .{},
        version: chain.NumCol(scope, path, "version", i64, nullable) = .{},
        token: chain.TextCol(scope, path, "token", []const u8, nullable) = .{},
        created_by: chain.NumCol(scope, path, "created_by", i64, nullable) = .{},
        created_at: chain.NumCol(scope, path, "created_at", i64, nullable) = .{},
        updated_at: chain.NumCol(scope, path, "updated_at", ?i64, nullable) = .{},
        deleted_at: chain.NumCol(scope, path, "deleted_at", ?i64, nullable) = .{},
        /// 多对一 → Folder
        pub fn folder(_: @This()) Folder(scope, orm.joinPath(path, "folder"), nullable) {
            return .{};
        }
    };
}

/// 根上的 Dept 引用
pub const dept: Dept("", "", false) = .{};
/// Dept 自己这张表：data_scope、关系的条件里指目标表
pub const dept_self: Dept(chain.self_scope, "", false) = .{};
/// 声明关系的 Dept：manyOn / oneOn 的条件里用
pub const dept_owner: Dept(chain.owner_scope, "", false) = .{};

/// Dept（t_dept）
pub fn Dept(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.Dept;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.dept.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) Dept(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i64, nullable) = .{},
        parent_id: chain.NumCol(scope, path, "parent_id", ?i64, nullable) = .{},
        name: chain.TextCol(scope, path, "name", []const u8, nullable) = .{},
        /// 多对一 → Dept
        pub fn parent(_: @This()) Dept(scope, orm.joinPath(path, "parent"), true) {
            return .{};
        }
        /// 一对多 → Dept
        pub fn children(_: @This()) chain.ManyOf(schema.Dept, schema.Dept, scope, path, "children", Dept(chain.innerScope(scope, path, "children"), "", false)) {
            return .empty;
        }
    };
}

/// 根上的 Doc 引用
pub const doc: Doc("", "", false) = .{};
/// Doc 自己这张表：data_scope、关系的条件里指目标表
pub const doc_self: Doc(chain.self_scope, "", false) = .{};
/// 声明关系的 Doc：manyOn / oneOn 的条件里用
pub const doc_owner: Doc(chain.owner_scope, "", false) = .{};

/// Doc（t_doc）
pub fn Doc(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.Doc;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.doc.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) Doc(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i64, nullable) = .{},
        owner_id: chain.NumCol(scope, path, "owner_id", i64, nullable) = .{},
        title: chain.TextCol(scope, path, "title", []const u8, nullable) = .{},
        public: chain.Col(scope, path, "public", bool, nullable) = .{},
    };
}

/// 根上的 AuditEntry 引用
pub const audit_entry: AuditEntry("", "", false) = .{};
/// AuditEntry 自己这张表：data_scope、关系的条件里指目标表
pub const audit_entry_self: AuditEntry(chain.self_scope, "", false) = .{};
/// 声明关系的 AuditEntry：manyOn / oneOn 的条件里用
pub const audit_entry_owner: AuditEntry(chain.owner_scope, "", false) = .{};

/// AuditEntry（t_audit）
pub fn AuditEntry(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.AuditEntry;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.audit_entry.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) AuditEntry(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i64, nullable) = .{},
        user_id: chain.NumCol(scope, path, "user_id", i64, nullable) = .{},
        action: chain.TextCol(scope, path, "action", []const u8, nullable) = .{},
        table_name: chain.TextCol(scope, path, "table_name", []const u8, nullable) = .{},
        affected: chain.NumCol(scope, path, "affected", i64, nullable) = .{},
    };
}

/// 根上的 Comment 引用
pub const comment: Comment("", "", false) = .{};
/// Comment 自己这张表：data_scope、关系的条件里指目标表
pub const comment_self: Comment(chain.self_scope, "", false) = .{};
/// 声明关系的 Comment：manyOn / oneOn 的条件里用
pub const comment_owner: Comment(chain.owner_scope, "", false) = .{};

/// Comment（t_comment）
pub fn Comment(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.Comment;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.comment.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) Comment(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i64, nullable) = .{},
        post_id: chain.NumCol(scope, path, "post_id", i64, nullable) = .{},
        body: chain.TextCol(scope, path, "body", []const u8, nullable) = .{},
        /// 多对一 → Post
        pub fn post(_: @This()) Post(scope, orm.joinPath(path, "post"), nullable) {
            return .{};
        }
    };
}
