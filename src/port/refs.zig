// 生成的，不要手改：实体变了跑 zig build gen-refs
const chain = @import("../orm/chain.zig");
const orm = @import("../orm/orm.zig");
const schema = @import("fixture.zig");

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
        /// 一对多 → User
        pub fn users(_: @This()) chain.ManyOf(schema.Company, schema.User, scope, path, "users", User(chain.innerScope(scope, path, "users"), "", false)) {
            return .empty;
        }
        /// 直达的对多 → Post
        pub fn posts(_: @This()) chain.ManyOf(schema.Company, schema.Post, scope, path, "posts", Post(chain.innerScope(scope, path, "posts"), "", false)) {
            return .empty;
        }
        /// 直达的对多 → Comment
        pub fn comments(_: @This()) chain.ManyOf(schema.Company, schema.Comment, scope, path, "comments", Comment(chain.innerScope(scope, path, "comments"), "", false)) {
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
        attrs: chain.JsonCol(scope, path, "attrs", @FieldType(schema.User, "attrs"), nullable) = .{},
        created_at: chain.TimeCol(scope, path, "created_at", @FieldType(schema.User, "created_at"), nullable) = .{},
        /// 计算属性
        pub fn label(self: @This()) @TypeOf(schema.User.computed.label(self)) {
            return schema.User.computed.label(self);
        }
        /// 计算属性
        pub fn stage(self: @This()) @TypeOf(schema.User.computed.stage(self)) {
            return schema.User.computed.stage(self);
        }
        /// 计算属性
        pub fn post_count(self: @This()) @TypeOf(schema.User.computed.post_count(self)) {
            return schema.User.computed.post_count(self);
        }
        /// 计算属性
        pub fn company_name(self: @This()) @TypeOf(schema.User.computed.company_name(self)) {
            return schema.User.computed.company_name(self);
        }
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
        /// 对多里取一条 → Post
        pub fn latest_post(_: @This()) Post(scope, orm.joinPath(path, "latest_post"), true) {
            return .{};
        }
        /// 直达的对多 → User
        pub fn peers(_: @This()) chain.ManyOf(schema.User, schema.User, scope, path, "peers", User(chain.innerScope(scope, path, "peers"), "", false)) {
            return .empty;
        }
        /// 任意条件的一对多 → Post
        pub fn big_posts(_: @This()) chain.ManyOf(schema.User, schema.Post, scope, path, "big_posts", Post(chain.innerScope(scope, path, "big_posts"), "", false)) {
            return .empty;
        }
        /// 一对多 → Post
        pub fn rich_posts(_: @This()) chain.ManyOf(schema.User, schema.Post, scope, path, "rich_posts", Post(chain.innerScope(scope, path, "rich_posts"), "", false)) {
            return .empty;
        }
        /// 多对一 → Company
        pub fn acme(_: @This()) Company(scope, orm.joinPath(path, "acme"), true) {
            return .{};
        }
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
        amount: chain.NumCol(scope, path, "amount", @FieldType(schema.Post, "amount"), nullable) = .{},
        /// 多对一 → User
        pub fn user(_: @This()) User(scope, orm.joinPath(path, "user"), nullable) {
            return .{};
        }
        /// 一对多 → Comment
        pub fn comments(_: @This()) chain.ManyOf(schema.Post, schema.Comment, scope, path, "comments", Comment(chain.innerScope(scope, path, "comments"), "", false)) {
            return .empty;
        }
        /// 直达的多对一 → Company
        pub fn company(_: @This()) Company(scope, orm.joinPath(path, "user.company"), true) {
            return .{};
        }
        /// 任意条件的多对一 → User
        pub fn author(_: @This()) User(scope, orm.joinPath(path, "author"), true) {
            return .{};
        }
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

/// 根上的 Member 引用
pub const member: Member("", "", false) = .{};
/// Member 自己这张表：data_scope、关系的条件里指目标表
pub const member_self: Member(chain.self_scope, "", false) = .{};
/// 声明关系的 Member：manyOn / oneOn 的条件里用
pub const member_owner: Member(chain.owner_scope, "", false) = .{};

/// Member（t_member）
pub fn Member(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.Member;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.member.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) Member(alias, "", false) {
            return .{};
        }
        tenant_id: chain.NumCol(scope, path, "tenant_id", i32, nullable) = .{},
        id: chain.NumCol(scope, path, "id", i32, nullable) = .{},
        name: chain.TextCol(scope, path, "name", []const u8, nullable) = .{},
        /// 一对多 → Note
        pub fn notes(_: @This()) chain.ManyOf(schema.Member, schema.Note, scope, path, "notes", Note(chain.innerScope(scope, path, "notes"), "", false)) {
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
        tenant_id: chain.NumCol(scope, path, "tenant_id", i32, nullable) = .{},
        member_id: chain.NumCol(scope, path, "member_id", i32, nullable) = .{},
        body: chain.TextCol(scope, path, "body", []const u8, nullable) = .{},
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
        title: chain.TextCol(scope, path, "title", []const u8, nullable) = .{},
        status: chain.Col(scope, path, "status", @FieldType(schema.Doc, "status"), nullable) = .{},
        deleted: chain.Col(scope, path, "deleted", bool, nullable) = .{},
        version: chain.NumCol(scope, path, "version", i32, nullable) = .{},
        created_by: chain.TextCol(scope, path, "created_by", []const u8, nullable) = .{},
        token: chain.TextCol(scope, path, "token", []const u8, nullable) = .{},
        updated_at: chain.TimeCol(scope, path, "updated_at", @FieldType(schema.Doc, "updated_at"), nullable) = .{},
        secret: chain.Col(scope, path, "secret", @FieldType(schema.Doc, "secret"), nullable) = .{},
    };
}

/// 根上的 AdultsUser 引用
pub const adults_user: AdultsUser("", "", false) = .{};
/// AdultsUser 自己这张表：data_scope、关系的条件里指目标表
pub const adults_user_self: AdultsUser(chain.self_scope, "", false) = .{};
/// 声明关系的 AdultsUser：manyOn / oneOn 的条件里用
pub const adults_user_owner: AdultsUser(chain.owner_scope, "", false) = .{};

/// AdultsUser（t_user）
pub fn AdultsUser(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.AdultsUser;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.adults_user.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) AdultsUser(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i64, nullable) = .{},
        name: chain.TextCol(scope, path, "name", []const u8, nullable) = .{},
        age: chain.NumCol(scope, path, "age", ?i32, nullable) = .{},
        company_id: chain.NumCol(scope, path, "company_id", ?i64, nullable) = .{},
        /// 一对多 → AdultsPost
        pub fn posts(_: @This()) chain.ManyOf(schema.AdultsUser, schema.AdultsPost, scope, path, "posts", AdultsPost(chain.innerScope(scope, path, "posts"), "", false)) {
            return .empty;
        }
    };
}

/// 根上的 AdultsPost 引用
pub const adults_post: AdultsPost("", "", false) = .{};
/// AdultsPost 自己这张表：data_scope、关系的条件里指目标表
pub const adults_post_self: AdultsPost(chain.self_scope, "", false) = .{};
/// 声明关系的 AdultsPost：manyOn / oneOn 的条件里用
pub const adults_post_owner: AdultsPost(chain.owner_scope, "", false) = .{};

/// AdultsPost（t_post）
pub fn AdultsPost(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.AdultsPost;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.adults_post.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) AdultsPost(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i64, nullable) = .{},
        user_id: chain.NumCol(scope, path, "user_id", i64, nullable) = .{},
        title: chain.TextCol(scope, path, "title", []const u8, nullable) = .{},
        /// 多对一 → AdultsUser
        pub fn user(_: @This()) AdultsUser(scope, orm.joinPath(path, "user"), nullable) {
            return .{};
        }
    };
}

/// 根上的 AdultsCompany 引用
pub const adults_company: AdultsCompany("", "", false) = .{};
/// AdultsCompany 自己这张表：data_scope、关系的条件里指目标表
pub const adults_company_self: AdultsCompany(chain.self_scope, "", false) = .{};
/// 声明关系的 AdultsCompany：manyOn / oneOn 的条件里用
pub const adults_company_owner: AdultsCompany(chain.owner_scope, "", false) = .{};

/// AdultsCompany（t_company）
pub fn AdultsCompany(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.AdultsCompany;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.adults_company.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) AdultsCompany(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i64, nullable) = .{},
        name: chain.TextCol(scope, path, "name", []const u8, nullable) = .{},
        /// 一对多 → AdultsUser
        pub fn users(_: @This()) chain.ManyOf(schema.AdultsCompany, schema.AdultsUser, scope, path, "users", AdultsUser(chain.innerScope(scope, path, "users"), "", false)) {
            return .empty;
        }
    };
}

/// 根上的 FilledUser 引用
pub const filled_user: FilledUser("", "", false) = .{};
/// FilledUser 自己这张表：data_scope、关系的条件里指目标表
pub const filled_user_self: FilledUser(chain.self_scope, "", false) = .{};
/// 声明关系的 FilledUser：manyOn / oneOn 的条件里用
pub const filled_user_owner: FilledUser(chain.owner_scope, "", false) = .{};

/// FilledUser（t_user）
pub fn FilledUser(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.FilledUser;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.filled_user.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) FilledUser(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i64, nullable) = .{},
        name: chain.TextCol(scope, path, "name", []const u8, nullable) = .{},
        age: chain.NumCol(scope, path, "age", ?i32, nullable) = .{},
        company_id: chain.NumCol(scope, path, "company_id", ?i64, nullable) = .{},
        attrs: chain.JsonCol(scope, path, "attrs", @FieldType(schema.FilledUser, "attrs"), nullable) = .{},
        created_at: chain.TimeCol(scope, path, "created_at", @FieldType(schema.FilledUser, "created_at"), nullable) = .{},
    };
}

/// 根上的 FilledPost 引用
pub const filled_post: FilledPost("", "", false) = .{};
/// FilledPost 自己这张表：data_scope、关系的条件里指目标表
pub const filled_post_self: FilledPost(chain.self_scope, "", false) = .{};
/// 声明关系的 FilledPost：manyOn / oneOn 的条件里用
pub const filled_post_owner: FilledPost(chain.owner_scope, "", false) = .{};

/// FilledPost（t_post）
pub fn FilledPost(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.FilledPost;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.filled_post.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) FilledPost(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i64, nullable) = .{},
        user_id: chain.NumCol(scope, path, "user_id", i64, nullable) = .{},
        title: chain.TextCol(scope, path, "title", []const u8, nullable) = .{},
        amount: chain.NumCol(scope, path, "amount", @FieldType(schema.FilledPost, "amount"), nullable) = .{},
    };
}

/// 根上的 FnItem 引用
pub const fn_item: FnItem("", "", false) = .{};
/// FnItem 自己这张表：data_scope、关系的条件里指目标表
pub const fn_item_self: FnItem(chain.self_scope, "", false) = .{};
/// 声明关系的 FnItem：manyOn / oneOn 的条件里用
pub const fn_item_owner: FnItem(chain.owner_scope, "", false) = .{};

/// FnItem（t_fn_item）
pub fn FnItem(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.FnItem;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.fn_item.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) FnItem(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i32, nullable) = .{},
        name: chain.TextCol(scope, path, "name", []const u8, nullable) = .{},
        attrs: chain.JsonCol(scope, path, "attrs", @FieldType(schema.FnItem, "attrs"), nullable) = .{},
    };
}

/// 根上的 Item 引用
pub const item: Item("", "", false) = .{};
/// Item 自己这张表：data_scope、关系的条件里指目标表
pub const item_self: Item(chain.self_scope, "", false) = .{};
/// 声明关系的 Item：manyOn / oneOn 的条件里用
pub const item_owner: Item(chain.owner_scope, "", false) = .{};

/// Item（t_item）
pub fn Item(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.Item;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.item.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) Item(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i32, nullable) = .{},
        name: chain.TextCol(scope, path, "name", []const u8, nullable) = .{},
        price: chain.NumCol(scope, path, "price", @FieldType(schema.Item, "price"), nullable) = .{},
        stock: chain.NumCol(scope, path, "stock", i32, nullable) = .{},
        day: chain.TimeCol(scope, path, "day", @FieldType(schema.Item, "day"), nullable) = .{},
        at: chain.TimeCol(scope, path, "at", @FieldType(schema.Item, "at"), nullable) = .{},
    };
}

/// 根上的 TenantOrder 引用
pub const tenant_order: TenantOrder("", "", false) = .{};
/// TenantOrder 自己这张表：data_scope、关系的条件里指目标表
pub const tenant_order_self: TenantOrder(chain.self_scope, "", false) = .{};
/// 声明关系的 TenantOrder：manyOn / oneOn 的条件里用
pub const tenant_order_owner: TenantOrder(chain.owner_scope, "", false) = .{};

/// TenantOrder（t_order）
pub fn TenantOrder(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.TenantOrder;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.tenant_order.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) TenantOrder(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i64, nullable) = .{},
        tenant_id: chain.NumCol(scope, path, "tenant_id", i32, nullable) = .{},
        customer_id: chain.NumCol(scope, path, "customer_id", i32, nullable) = .{},
        /// 多对一 → TenantCustomer
        pub fn customer(_: @This()) TenantCustomer(scope, orm.joinPath(path, "customer"), nullable) {
            return .{};
        }
    };
}

/// 根上的 TenantCustomer 引用
pub const tenant_customer: TenantCustomer("", "", false) = .{};
/// TenantCustomer 自己这张表：data_scope、关系的条件里指目标表
pub const tenant_customer_self: TenantCustomer(chain.self_scope, "", false) = .{};
/// 声明关系的 TenantCustomer：manyOn / oneOn 的条件里用
pub const tenant_customer_owner: TenantCustomer(chain.owner_scope, "", false) = .{};

/// TenantCustomer（t_customer）
pub fn TenantCustomer(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.TenantCustomer;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.tenant_customer.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) TenantCustomer(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i32, nullable) = .{},
        tenant_id: chain.NumCol(scope, path, "tenant_id", i32, nullable) = .{},
        name: chain.TextCol(scope, path, "name", []const u8, nullable) = .{},
        /// 一对多 → TenantOrder
        pub fn orders(_: @This()) chain.ManyOf(schema.TenantCustomer, schema.TenantOrder, scope, path, "orders", TenantOrder(chain.innerScope(scope, path, "orders"), "", false)) {
            return .empty;
        }
    };
}

/// 根上的 GuardCustomer 引用
pub const guard_customer: GuardCustomer("", "", false) = .{};
/// GuardCustomer 自己这张表：data_scope、关系的条件里指目标表
pub const guard_customer_self: GuardCustomer(chain.self_scope, "", false) = .{};
/// 声明关系的 GuardCustomer：manyOn / oneOn 的条件里用
pub const guard_customer_owner: GuardCustomer(chain.owner_scope, "", false) = .{};

/// GuardCustomer（t_guard_customer）
pub fn GuardCustomer(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.GuardCustomer;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.guard_customer.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) GuardCustomer(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i32, nullable) = .{},
        tenant_id: chain.NumCol(scope, path, "tenant_id", i32, nullable) = .{},
        owner_id: chain.NumCol(scope, path, "owner_id", i32, nullable) = .{},
        deleted: chain.Col(scope, path, "deleted", bool, nullable) = .{},
    };
}

/// 根上的 ScopedCustomer 引用
pub const scoped_customer: ScopedCustomer("", "", false) = .{};
/// ScopedCustomer 自己这张表：data_scope、关系的条件里指目标表
pub const scoped_customer_self: ScopedCustomer(chain.self_scope, "", false) = .{};
/// 声明关系的 ScopedCustomer：manyOn / oneOn 的条件里用
pub const scoped_customer_owner: ScopedCustomer(chain.owner_scope, "", false) = .{};

/// ScopedCustomer（t_guard_customer）
pub fn ScopedCustomer(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.ScopedCustomer;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.scoped_customer.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) ScopedCustomer(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i32, nullable) = .{},
        tenant_id: chain.NumCol(scope, path, "tenant_id", i32, nullable) = .{},
        owner_id: chain.NumCol(scope, path, "owner_id", i32, nullable) = .{},
        deleted: chain.Col(scope, path, "deleted", bool, nullable) = .{},
        /// 一对多 → GuardOrder
        pub fn orders(_: @This()) chain.ManyOf(schema.ScopedCustomer, schema.GuardOrder, scope, path, "orders", GuardOrder(chain.innerScope(scope, path, "orders"), "", false)) {
            return .empty;
        }
    };
}

/// 根上的 GuardOrder 引用
pub const guard_order: GuardOrder("", "", false) = .{};
/// GuardOrder 自己这张表：data_scope、关系的条件里指目标表
pub const guard_order_self: GuardOrder(chain.self_scope, "", false) = .{};
/// 声明关系的 GuardOrder：manyOn / oneOn 的条件里用
pub const guard_order_owner: GuardOrder(chain.owner_scope, "", false) = .{};

/// GuardOrder（t_guard_order）
pub fn GuardOrder(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.GuardOrder;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.guard_order.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) GuardOrder(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i32, nullable) = .{},
        tenant_id: chain.NumCol(scope, path, "tenant_id", i32, nullable) = .{},
        customer_id: chain.NumCol(scope, path, "customer_id", i32, nullable) = .{},
        deleted: chain.Col(scope, path, "deleted", bool, nullable) = .{},
    };
}

/// 根上的 Reader 引用
pub const reader: Reader("", "", false) = .{};
/// Reader 自己这张表：data_scope、关系的条件里指目标表
pub const reader_self: Reader(chain.self_scope, "", false) = .{};
/// 声明关系的 Reader：manyOn / oneOn 的条件里用
pub const reader_owner: Reader(chain.owner_scope, "", false) = .{};

/// Reader（t_reader）
pub fn Reader(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.Reader;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.reader.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) Reader(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i32, nullable) = .{},
        name: chain.TextCol(scope, path, "name", []const u8, nullable) = .{},
        book_ids: chain.TextCol(scope, path, "book_ids", []const u8, nullable) = .{},
        /// 任意条件的一对多 → CsvBook
        pub fn books(_: @This()) chain.ManyOf(schema.Reader, schema.CsvBook, scope, path, "books", CsvBook(chain.innerScope(scope, path, "books"), "", false)) {
            return .empty;
        }
    };
}

/// 根上的 CsvBook 引用
pub const csv_book: CsvBook("", "", false) = .{};
/// CsvBook 自己这张表：data_scope、关系的条件里指目标表
pub const csv_book_self: CsvBook(chain.self_scope, "", false) = .{};
/// 声明关系的 CsvBook：manyOn / oneOn 的条件里用
pub const csv_book_owner: CsvBook(chain.owner_scope, "", false) = .{};

/// CsvBook（t_csv_book）
pub fn CsvBook(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.CsvBook;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.csv_book.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) CsvBook(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i32, nullable) = .{},
        title: chain.TextCol(scope, path, "title", []const u8, nullable) = .{},
        /// 任意条件的一对多 → Reader
        pub fn readers(_: @This()) chain.ManyOf(schema.CsvBook, schema.Reader, scope, path, "readers", Reader(chain.innerScope(scope, path, "readers"), "", false)) {
            return .empty;
        }
    };
}

/// 根上的 PathDept 引用
pub const path_dept: PathDept("", "", false) = .{};
/// PathDept 自己这张表：data_scope、关系的条件里指目标表
pub const path_dept_self: PathDept(chain.self_scope, "", false) = .{};
/// 声明关系的 PathDept：manyOn / oneOn 的条件里用
pub const path_dept_owner: PathDept(chain.owner_scope, "", false) = .{};

/// PathDept（t_path_dept）
pub fn PathDept(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.PathDept;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.path_dept.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) PathDept(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i32, nullable) = .{},
        path: chain.TextCol(scope, path, "path", []const u8, nullable) = .{},
        name: chain.TextCol(scope, path, "name", []const u8, nullable) = .{},
        /// 任意条件的一对多 → PathDept
        pub fn descendants(_: @This()) chain.ManyOf(schema.PathDept, schema.PathDept, scope, path, "descendants", PathDept(chain.innerScope(scope, path, "descendants"), "", false)) {
            return .empty;
        }
        /// 任意条件的多对一 → PathDept
        pub fn parent(_: @This()) PathDept(scope, orm.joinPath(path, "parent"), true) {
            return .{};
        }
    };
}

/// 根上的 Org 引用
pub const org: Org("", "", false) = .{};
/// Org 自己这张表：data_scope、关系的条件里指目标表
pub const org_self: Org(chain.self_scope, "", false) = .{};
/// 声明关系的 Org：manyOn / oneOn 的条件里用
pub const org_owner: Org(chain.owner_scope, "", false) = .{};

/// Org（t_org）
pub fn Org(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.Org;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.org.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) Org(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i32, nullable) = .{},
        name: chain.TextCol(scope, path, "name", []const u8, nullable) = .{},
        deleted: chain.Col(scope, path, "deleted", bool, nullable) = .{},
    };
}

/// 根上的 Staff 引用
pub const staff: Staff("", "", false) = .{};
/// Staff 自己这张表：data_scope、关系的条件里指目标表
pub const staff_self: Staff(chain.self_scope, "", false) = .{};
/// 声明关系的 Staff：manyOn / oneOn 的条件里用
pub const staff_owner: Staff(chain.owner_scope, "", false) = .{};

/// Staff（t_staff）
pub fn Staff(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.Staff;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.staff.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) Staff(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i32, nullable) = .{},
        name: chain.TextCol(scope, path, "name", []const u8, nullable) = .{},
        org_id: chain.NumCol(scope, path, "org_id", ?i32, nullable) = .{},
        code: chain.TextCol(scope, path, "code", []const u8, nullable) = .{},
        /// 多对一 → Org
        pub fn org(_: @This()) Org(scope, orm.joinPath(path, "org"), true) {
            return .{};
        }
        /// 多对一 → Org
        pub fn required_org(_: @This()) Org(scope, orm.joinPath(path, "required_org"), nullable) {
            return .{};
        }
        /// 多对一 → Org
        pub fn any_org(_: @This()) Org(scope, orm.joinPath(path, "any_org"), true) {
            return .{};
        }
        /// 一对多 → StaffBadge
        pub fn badges(_: @This()) chain.ManyOf(schema.Staff, schema.StaffBadge, scope, path, "badges", StaffBadge(chain.innerScope(scope, path, "badges"), "", false)) {
            return .empty;
        }
    };
}

/// 根上的 StaffBadge 引用
pub const staff_badge: StaffBadge("", "", false) = .{};
/// StaffBadge 自己这张表：data_scope、关系的条件里指目标表
pub const staff_badge_self: StaffBadge(chain.self_scope, "", false) = .{};
/// 声明关系的 StaffBadge：manyOn / oneOn 的条件里用
pub const staff_badge_owner: StaffBadge(chain.owner_scope, "", false) = .{};

/// StaffBadge（t_staff_badge）
pub fn StaffBadge(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.StaffBadge;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.staff_badge.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) StaffBadge(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i32, nullable) = .{},
        staff_code: chain.TextCol(scope, path, "staff_code", []const u8, nullable) = .{},
        label: chain.TextCol(scope, path, "label", []const u8, nullable) = .{},
    };
}

/// 根上的 Author 引用
pub const author: Author("", "", false) = .{};
/// Author 自己这张表：data_scope、关系的条件里指目标表
pub const author_self: Author(chain.self_scope, "", false) = .{};
/// 声明关系的 Author：manyOn / oneOn 的条件里用
pub const author_owner: Author(chain.owner_scope, "", false) = .{};

/// Author（t_author）
pub fn Author(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.Author;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.author.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) Author(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i32, nullable) = .{},
        name: chain.TextCol(scope, path, "name", []const u8, nullable) = .{},
        /// 一对多 → Book
        pub fn books(_: @This()) chain.ManyOf(schema.Author, schema.Book, scope, path, "books", Book(chain.innerScope(scope, path, "books"), "", false)) {
            return .empty;
        }
        /// 对多里取一条 → Book
        pub fn latest_book(_: @This()) Book(scope, orm.joinPath(path, "latest_book"), true) {
            return .{};
        }
        /// 对多里取一条 → Book
        pub fn newest_row(_: @This()) Book(scope, orm.joinPath(path, "newest_row"), true) {
            return .{};
        }
        /// 对多里取一条 → Book
        pub fn priciest_book(_: @This()) Book(scope, orm.joinPath(path, "priciest_book"), true) {
            return .{};
        }
        /// 对多里取一条 → Book
        pub fn latest_published(_: @This()) Book(scope, orm.joinPath(path, "latest_published"), true) {
            return .{};
        }
    };
}

/// 根上的 Book 引用
pub const book: Book("", "", false) = .{};
/// Book 自己这张表：data_scope、关系的条件里指目标表
pub const book_self: Book(chain.self_scope, "", false) = .{};
/// 声明关系的 Book：manyOn / oneOn 的条件里用
pub const book_owner: Book(chain.owner_scope, "", false) = .{};

/// Book（t_book）
pub fn Book(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.Book;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.book.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) Book(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i32, nullable) = .{},
        author_id: chain.NumCol(scope, path, "author_id", i32, nullable) = .{},
        title: chain.TextCol(scope, path, "title", []const u8, nullable) = .{},
        price: chain.NumCol(scope, path, "price", i32, nullable) = .{},
        year: chain.NumCol(scope, path, "year", i32, nullable) = .{},
        published: chain.Col(scope, path, "published", bool, nullable) = .{},
        /// 多对一 → Author
        pub fn author(_: @This()) Author(scope, orm.joinPath(path, "author"), nullable) {
            return .{};
        }
        /// 一对多 → Shelf
        pub fn shelves(_: @This()) chain.ManyOf(schema.Book, schema.Shelf, scope, path, "shelves", Shelf(chain.innerScope(scope, path, "shelves"), "", false)) {
            return .empty;
        }
        /// 对多里取一条 → Shelf
        pub fn lowest_shelf(_: @This()) Shelf(scope, orm.joinPath(path, "lowest_shelf"), true) {
            return .{};
        }
    };
}

/// 根上的 Shelf 引用
pub const shelf: Shelf("", "", false) = .{};
/// Shelf 自己这张表：data_scope、关系的条件里指目标表
pub const shelf_self: Shelf(chain.self_scope, "", false) = .{};
/// 声明关系的 Shelf：manyOn / oneOn 的条件里用
pub const shelf_owner: Shelf(chain.owner_scope, "", false) = .{};

/// Shelf（t_shelf）
pub fn Shelf(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.Shelf;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.shelf.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) Shelf(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i32, nullable) = .{},
        book_id: chain.NumCol(scope, path, "book_id", i32, nullable) = .{},
        floor: chain.NumCol(scope, path, "floor", i32, nullable) = .{},
    };
}

/// 根上的 PostCopy 引用
pub const post_copy: PostCopy("", "", false) = .{};
/// PostCopy 自己这张表：data_scope、关系的条件里指目标表
pub const post_copy_self: PostCopy(chain.self_scope, "", false) = .{};
/// 声明关系的 PostCopy：manyOn / oneOn 的条件里用
pub const post_copy_owner: PostCopy(chain.owner_scope, "", false) = .{};

/// PostCopy（t_post_copy）
pub fn PostCopy(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.PostCopy;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.post_copy.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) PostCopy(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i64, nullable) = .{},
        user_id: chain.NumCol(scope, path, "user_id", i64, nullable) = .{},
        title: chain.TextCol(scope, path, "title", []const u8, nullable) = .{},
        amount: chain.NumCol(scope, path, "amount", @FieldType(schema.PostCopy, "amount"), nullable) = .{},
    };
}

/// 根上的 Ticket 引用
pub const ticket: Ticket("", "", false) = .{};
/// Ticket 自己这张表：data_scope、关系的条件里指目标表
pub const ticket_self: Ticket(chain.self_scope, "", false) = .{};
/// 声明关系的 Ticket：manyOn / oneOn 的条件里用
pub const ticket_owner: Ticket(chain.owner_scope, "", false) = .{};

/// Ticket（t_ticket）
pub fn Ticket(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.Ticket;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.ticket.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) Ticket(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i32, nullable) = .{},
        code: chain.TextCol(scope, path, "code", []const u8, nullable) = .{},
        title: chain.TextCol(scope, path, "title", []const u8, nullable) = .{},
        deleted: chain.Col(scope, path, "deleted", bool, nullable) = .{},
        deleted_by: chain.TextCol(scope, path, "deleted_by", ?[]const u8, nullable) = .{},
        note: chain.TextCol(scope, path, "note", @FieldType(schema.Ticket, "note"), nullable) = .{},
    };
}

/// 根上的 Tag 引用
pub const tag: Tag("", "", false) = .{};
/// Tag 自己这张表：data_scope、关系的条件里指目标表
pub const tag_self: Tag(chain.self_scope, "", false) = .{};
/// 声明关系的 Tag：manyOn / oneOn 的条件里用
pub const tag_owner: Tag(chain.owner_scope, "", false) = .{};

/// Tag（t_tag）
pub fn Tag(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.Tag;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.tag.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) Tag(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i32, nullable) = .{},
        name: chain.TextCol(scope, path, "name", []const u8, nullable) = .{},
    };
}

/// 根上的 VNote 引用
pub const v_note: VNote("", "", false) = .{};
/// VNote 自己这张表：data_scope、关系的条件里指目标表
pub const v_note_self: VNote(chain.self_scope, "", false) = .{};
/// 声明关系的 VNote：manyOn / oneOn 的条件里用
pub const v_note_owner: VNote(chain.owner_scope, "", false) = .{};

/// VNote（t_vnote）
pub fn VNote(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.VNote;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.v_note.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) VNote(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i32, nullable) = .{},
        body: chain.TextCol(scope, path, "body", []const u8, nullable) = .{},
        rev: chain.TextCol(scope, path, "rev", []const u8, nullable) = .{},
    };
}

/// 根上的 NamedAuthor 引用
pub const named_author: NamedAuthor("", "", false) = .{};
/// NamedAuthor 自己这张表：data_scope、关系的条件里指目标表
pub const named_author_self: NamedAuthor(chain.self_scope, "", false) = .{};
/// 声明关系的 NamedAuthor：manyOn / oneOn 的条件里用
pub const named_author_owner: NamedAuthor(chain.owner_scope, "", false) = .{};

/// NamedAuthor（t_named_author）
pub fn NamedAuthor(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.NamedAuthor;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.named_author.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) NamedAuthor(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i32, nullable) = .{},
        name: chain.TextCol(scope, path, "name", []const u8, nullable) = .{},
        /// 一对多 → NamedBook
        pub fn books(_: @This()) chain.ManyOf(schema.NamedAuthor, schema.NamedBook, scope, path, "books", NamedBook(chain.innerScope(scope, path, "books"), "", false)) {
            return .empty;
        }
    };
}

/// 根上的 NamedBook 引用
pub const named_book: NamedBook("", "", false) = .{};
/// NamedBook 自己这张表：data_scope、关系的条件里指目标表
pub const named_book_self: NamedBook(chain.self_scope, "", false) = .{};
/// 声明关系的 NamedBook：manyOn / oneOn 的条件里用
pub const named_book_owner: NamedBook(chain.owner_scope, "", false) = .{};

/// NamedBook（t_named_book）
pub fn NamedBook(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.NamedBook;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.named_book.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) NamedBook(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i32, nullable) = .{},
        author_name: chain.TextCol(scope, path, "author_name", []const u8, nullable) = .{},
        title: chain.TextCol(scope, path, "title", []const u8, nullable) = .{},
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
        id: chain.NumCol(scope, path, "id", i32, nullable) = .{},
        tags: chain.ArrCol(scope, path, "tags", @FieldType(schema.Article, "tags"), nullable) = .{},
        scores: chain.ArrCol(scope, path, "scores", @FieldType(schema.Article, "scores"), nullable) = .{},
        days: chain.ArrCol(scope, path, "days", @FieldType(schema.Article, "days"), nullable) = .{},
        stamps: chain.ArrCol(scope, path, "stamps", @FieldType(schema.Article, "stamps"), nullable) = .{},
        bigs: chain.ArrCol(scope, path, "bigs", @FieldType(schema.Article, "bigs"), nullable) = .{},
        prices: chain.ArrCol(scope, path, "prices", @FieldType(schema.Article, "prices"), nullable) = .{},
        uuids: chain.ArrCol(scope, path, "uuids", @FieldType(schema.Article, "uuids"), nullable) = .{},
    };
}

/// 根上的 Ext 引用
pub const ext: Ext("", "", false) = .{};
/// Ext 自己这张表：data_scope、关系的条件里指目标表
pub const ext_self: Ext(chain.self_scope, "", false) = .{};
/// 声明关系的 Ext：manyOn / oneOn 的条件里用
pub const ext_owner: Ext(chain.owner_scope, "", false) = .{};

/// Ext（t_ext）
pub fn Ext(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.Ext;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.ext.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) Ext(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i64, nullable) = .{},
        amount: chain.NumCol(scope, path, "amount", @FieldType(schema.Ext, "amount"), nullable) = .{},
        big: chain.NumCol(scope, path, "big", i64, nullable) = .{},
        day: chain.TimeCol(scope, path, "day", @FieldType(schema.Ext, "day"), nullable) = .{},
        starts_at: chain.TimeCol(scope, path, "starts_at", @FieldType(schema.Ext, "starts_at"), nullable) = .{},
        at: chain.TimeCol(scope, path, "at", @FieldType(schema.Ext, "at"), nullable) = .{},
        clock: chain.Col(scope, path, "clock", @FieldType(schema.Ext, "clock"), nullable) = .{},
        raw: chain.Col(scope, path, "raw", @FieldType(schema.Ext, "raw"), nullable) = .{},
    };
}

/// 根上的 Pref 引用
pub const pref: Pref("", "", false) = .{};
/// Pref 自己这张表：data_scope、关系的条件里指目标表
pub const pref_self: Pref(chain.self_scope, "", false) = .{};
/// 声明关系的 Pref：manyOn / oneOn 的条件里用
pub const pref_owner: Pref(chain.owner_scope, "", false) = .{};

/// Pref（t_jpref）
pub fn Pref(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.Pref;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.pref.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) Pref(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i32, nullable) = .{},
        settings: chain.JsonCol(scope, path, "settings", @FieldType(schema.Pref, "settings"), nullable) = .{},
    };
}

/// 根上的 JOrder 引用
pub const j_order: JOrder("", "", false) = .{};
/// JOrder 自己这张表：data_scope、关系的条件里指目标表
pub const j_order_self: JOrder(chain.self_scope, "", false) = .{};
/// 声明关系的 JOrder：manyOn / oneOn 的条件里用
pub const j_order_owner: JOrder(chain.owner_scope, "", false) = .{};

/// JOrder（t_jorder）
pub fn JOrder(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.JOrder;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.j_order.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) JOrder(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i32, nullable) = .{},
        body: chain.JsonCol(scope, path, "body", @FieldType(schema.JOrder, "body"), nullable) = .{},
    };
}

/// 根上的 Topic 引用
pub const topic: Topic("", "", false) = .{};
/// Topic 自己这张表：data_scope、关系的条件里指目标表
pub const topic_self: Topic(chain.self_scope, "", false) = .{};
/// 声明关系的 Topic：manyOn / oneOn 的条件里用
pub const topic_owner: Topic(chain.owner_scope, "", false) = .{};

/// Topic（t_topic_json）
pub fn Topic(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.Topic;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.topic.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) Topic(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i32, nullable) = .{},
        extra: chain.JsonCol(scope, path, "extra", @FieldType(schema.Topic, "extra"), nullable) = .{},
    };
}

/// 根上的 Account 引用
pub const account: Account("", "", false) = .{};
/// Account 自己这张表：data_scope、关系的条件里指目标表
pub const account_self: Account(chain.self_scope, "", false) = .{};
/// 声明关系的 Account：manyOn / oneOn 的条件里用
pub const account_owner: Account(chain.owner_scope, "", false) = .{};

/// Account（t_account）
pub fn Account(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.Account;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.account.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) Account(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i64, nullable) = .{},
        profile: chain.JsonCol(scope, path, "profile", @FieldType(schema.Account, "profile"), nullable) = .{},
    };
}

/// 根上的 SecretUser 引用
pub const secret_user: SecretUser("", "", false) = .{};
/// SecretUser 自己这张表：data_scope、关系的条件里指目标表
pub const secret_user_self: SecretUser(chain.self_scope, "", false) = .{};
/// 声明关系的 SecretUser：manyOn / oneOn 的条件里用
pub const secret_user_owner: SecretUser(chain.owner_scope, "", false) = .{};

/// SecretUser（t_secret_user）
pub fn SecretUser(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.SecretUser;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.secret_user.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) SecretUser(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i32, nullable) = .{},
        phone: chain.TextCol(scope, path, "phone", @FieldType(schema.SecretUser, "phone"), nullable) = .{},
        id_card: chain.Col(scope, path, "id_card", @FieldType(schema.SecretUser, "id_card"), nullable) = .{},
    };
}

/// 根上的 Contact 引用
pub const contact: Contact("", "", false) = .{};
/// Contact 自己这张表：data_scope、关系的条件里指目标表
pub const contact_self: Contact(chain.self_scope, "", false) = .{};
/// 声明关系的 Contact：manyOn / oneOn 的条件里用
pub const contact_owner: Contact(chain.owner_scope, "", false) = .{};

/// Contact（t_contact）
pub fn Contact(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.Contact;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.contact.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) Contact(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i32, nullable) = .{},
        name: chain.TextCol(scope, path, "name", []const u8, nullable) = .{},
        phone: chain.TextCol(scope, path, "phone", []const u8, nullable) = .{},
    };
}

/// 根上的 Shop 引用
pub const shop: Shop("", "", false) = .{};
/// Shop 自己这张表：data_scope、关系的条件里指目标表
pub const shop_self: Shop(chain.self_scope, "", false) = .{};
/// 声明关系的 Shop：manyOn / oneOn 的条件里用
pub const shop_owner: Shop(chain.owner_scope, "", false) = .{};

/// Shop（t_shop）
pub fn Shop(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.Shop;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.shop.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) Shop(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i32, nullable) = .{},
        name: chain.TextCol(scope, path, "name", []const u8, nullable) = .{},
        /// 值对象
        address: struct {
            province: chain.TextCol(scope, path, "address__province", []const u8, nullable) = .{},
            city: chain.TextCol(scope, path, "address__city", []const u8, nullable) = .{},
            street: chain.TextCol(scope, path, "address__street", ?[]const u8, nullable) = .{},
            /// 值对象
            geo: struct {
                lat: chain.NumCol(scope, path, "address__geo__lat", f64, nullable) = .{},
                lng: chain.NumCol(scope, path, "address__geo__lng", f64, nullable) = .{},
            } = .{},
        } = .{},
        /// 值对象
        contact: struct {
            phone: chain.TextCol(scope, path, "contact__phone", ?[]const u8, nullable) = .{},
        } = .{},
        /// 一对多 → ShopOrder
        pub fn orders(_: @This()) chain.ManyOf(schema.Shop, schema.ShopOrder, scope, path, "orders", ShopOrder(chain.innerScope(scope, path, "orders"), "", false)) {
            return .empty;
        }
    };
}

/// 根上的 ShopOrder 引用
pub const shop_order: ShopOrder("", "", false) = .{};
/// ShopOrder 自己这张表：data_scope、关系的条件里指目标表
pub const shop_order_self: ShopOrder(chain.self_scope, "", false) = .{};
/// 声明关系的 ShopOrder：manyOn / oneOn 的条件里用
pub const shop_order_owner: ShopOrder(chain.owner_scope, "", false) = .{};

/// ShopOrder（t_shop_order）
pub fn ShopOrder(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.ShopOrder;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.shop_order.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) ShopOrder(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i32, nullable) = .{},
        shop_id: chain.NumCol(scope, path, "shop_id", i32, nullable) = .{},
        /// 多对一 → Shop
        pub fn shop(_: @This()) Shop(scope, orm.joinPath(path, "shop"), nullable) {
            return .{};
        }
    };
}

/// 根上的 Token 引用
pub const token: Token("", "", false) = .{};
/// Token 自己这张表：data_scope、关系的条件里指目标表
pub const token_self: Token(chain.self_scope, "", false) = .{};
/// 声明关系的 Token：manyOn / oneOn 的条件里用
pub const token_owner: Token(chain.owner_scope, "", false) = .{};

/// Token（t_token）
pub fn Token(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.Token;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.token.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) Token(alias, "", false) {
            return .{};
        }
        id: chain.Col(scope, path, "id", @FieldType(schema.Token, "id"), nullable) = .{},
        owner: chain.Col(scope, path, "owner", @FieldType(schema.Token, "owner"), nullable) = .{},
        hits: chain.NumCol(scope, path, "hits", i64, nullable) = .{},
        level: chain.Col(scope, path, "level", @FieldType(schema.Token, "level"), nullable) = .{},
    };
}

/// 根上的 Line 引用
pub const line: Line("", "", false) = .{};
/// Line 自己这张表：data_scope、关系的条件里指目标表
pub const line_self: Line(chain.self_scope, "", false) = .{};
/// 声明关系的 Line：manyOn / oneOn 的条件里用
pub const line_owner: Line(chain.owner_scope, "", false) = .{};

/// Line（t_gline）
pub fn Line(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.Line;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.line.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) Line(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i32, nullable) = .{},
        sku: chain.TextCol(scope, path, "sku", []const u8, nullable) = .{},
        qty: chain.NumCol(scope, path, "qty", i32, nullable) = .{},
        price: chain.NumCol(scope, path, "price", i32, nullable) = .{},
        total: chain.NumCol(scope, path, "total", i32, nullable) = .{},
    };
}

/// 根上的 BCustomer 引用
pub const b_customer: BCustomer("", "", false) = .{};
/// BCustomer 自己这张表：data_scope、关系的条件里指目标表
pub const b_customer_self: BCustomer(chain.self_scope, "", false) = .{};
/// 声明关系的 BCustomer：manyOn / oneOn 的条件里用
pub const b_customer_owner: BCustomer(chain.owner_scope, "", false) = .{};

/// BCustomer（t_bcustomer）
pub fn BCustomer(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.BCustomer;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.b_customer.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) BCustomer(alias, "", false) {
            return .{};
        }
        id: chain.Col(scope, path, "id", @FieldType(schema.BCustomer, "id"), nullable) = .{},
        name: chain.TextCol(scope, path, "name", []const u8, nullable) = .{},
        /// 一对多 → BOrder
        pub fn orders(_: @This()) chain.ManyOf(schema.BCustomer, schema.BOrder, scope, path, "orders", BOrder(chain.innerScope(scope, path, "orders"), "", false)) {
            return .empty;
        }
    };
}

/// 根上的 BOrder 引用
pub const b_order: BOrder("", "", false) = .{};
/// BOrder 自己这张表：data_scope、关系的条件里指目标表
pub const b_order_self: BOrder(chain.self_scope, "", false) = .{};
/// 声明关系的 BOrder：manyOn / oneOn 的条件里用
pub const b_order_owner: BOrder(chain.owner_scope, "", false) = .{};

/// BOrder（t_border）
pub fn BOrder(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.BOrder;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.b_order.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) BOrder(alias, "", false) {
            return .{};
        }
        id: chain.Col(scope, path, "id", @FieldType(schema.BOrder, "id"), nullable) = .{},
        customer_id: chain.Col(scope, path, "customer_id", @FieldType(schema.BOrder, "customer_id"), nullable) = .{},
        seller_id: chain.NumCol(scope, path, "seller_id", i64, nullable) = .{},
        /// 多对一 → BCustomer
        pub fn customer(_: @This()) BCustomer(scope, orm.joinPath(path, "customer"), nullable) {
            return .{};
        }
    };
}

/// 根上的 Payment 引用
pub const payment: Payment("", "", false) = .{};
/// Payment 自己这张表：data_scope、关系的条件里指目标表
pub const payment_self: Payment(chain.self_scope, "", false) = .{};
/// 声明关系的 Payment：manyOn / oneOn 的条件里用
pub const payment_owner: Payment(chain.owner_scope, "", false) = .{};

/// Payment（t_payment）
pub fn Payment(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.Payment;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.payment.as("x"), .{…})`
        pub fn as(_: @This(), comptime alias: []const u8) Payment(alias, "", false) {
            return .{};
        }
        id: chain.NumCol(scope, path, "id", i32, nullable) = .{},
        amount: chain.NumCol(scope, path, "amount", @FieldType(schema.Payment, "amount"), nullable) = .{},
        kind: chain.Col(scope, path, "kind", @FieldType(schema.Payment, "kind"), nullable) = .{},
        card_no: chain.TextCol(scope, path, "card_no", ?[]const u8, nullable) = .{},
        holder: chain.TextCol(scope, path, "holder", ?[]const u8, nullable) = .{},
        open_id: chain.TextCol(scope, path, "open_id", ?[]const u8, nullable) = .{},
    };
}

/// 根上的 TopPost 引用
pub const top_post: TopPost("", "", false) = .{};

/// TopPost（派生实体，当 CTE 时叫 top_post）
pub fn TopPost(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.TopPost;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.top_post.as("x"), .{…})`（读 with(...) 的 CTE）
        pub fn as(_: @This(), comptime alias: []const u8) TopPost(alias, "", false) {
            return .{};
        }
        /// join 一条选出它的查询（派生表）：`.leftJoin(s.of(q), .{…})`
        pub fn of(_: @This(), q: anytype) chain.SubRef(@This(), @TypeOf(q)) {
            return .{ .q = q };
        }
        id: chain.NumCol(scope, path, "id", i64, nullable) = .{},
        user_id: chain.NumCol(scope, path, "user_id", i64, nullable) = .{},
        rn: chain.NumCol(scope, path, "rn", i64, nullable) = .{},
    };
}

/// 根上的 PostId 引用
pub const post_id: PostId("", "", false) = .{};

/// PostId（派生实体，当 CTE 时叫 post_id）
pub fn PostId(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.PostId;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.post_id.as("x"), .{…})`（读 with(...) 的 CTE）
        pub fn as(_: @This(), comptime alias: []const u8) PostId(alias, "", false) {
            return .{};
        }
        /// join 一条选出它的查询（派生表）：`.leftJoin(s.of(q), .{…})`
        pub fn of(_: @This(), q: anytype) chain.SubRef(@This(), @TypeOf(q)) {
            return .{ .q = q };
        }
        id: chain.NumCol(scope, path, "id", i64, nullable) = .{},
    };
}

/// 根上的 NameRow 引用
pub const name_row: NameRow("", "", false) = .{};

/// NameRow（派生实体，当 CTE 时叫 name_row）
pub fn NameRow(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.NameRow;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.name_row.as("x"), .{…})`（读 with(...) 的 CTE）
        pub fn as(_: @This(), comptime alias: []const u8) NameRow(alias, "", false) {
            return .{};
        }
        /// join 一条选出它的查询（派生表）：`.leftJoin(s.of(q), .{…})`
        pub fn of(_: @This(), q: anytype) chain.SubRef(@This(), @TypeOf(q)) {
            return .{ .q = q };
        }
        name: chain.TextCol(scope, path, "name", []const u8, nullable) = .{},
    };
}

/// 根上的 NameAge 引用
pub const name_age: NameAge("", "", false) = .{};

/// NameAge（派生实体，当 CTE 时叫 name_age）
pub fn NameAge(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.NameAge;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.name_age.as("x"), .{…})`（读 with(...) 的 CTE）
        pub fn as(_: @This(), comptime alias: []const u8) NameAge(alias, "", false) {
            return .{};
        }
        /// join 一条选出它的查询（派生表）：`.leftJoin(s.of(q), .{…})`
        pub fn of(_: @This(), q: anytype) chain.SubRef(@This(), @TypeOf(q)) {
            return .{ .q = q };
        }
        name: chain.TextCol(scope, path, "name", []const u8, nullable) = .{},
        age: chain.NumCol(scope, path, "age", ?i32, nullable) = .{},
    };
}

/// 根上的 PostStats 引用
pub const post_stats: PostStats("", "", false) = .{};

/// PostStats（派生实体，当 CTE 时叫 post_stats）
pub fn PostStats(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.PostStats;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.post_stats.as("x"), .{…})`（读 with(...) 的 CTE）
        pub fn as(_: @This(), comptime alias: []const u8) PostStats(alias, "", false) {
            return .{};
        }
        /// join 一条选出它的查询（派生表）：`.leftJoin(s.of(q), .{…})`
        pub fn of(_: @This(), q: anytype) chain.SubRef(@This(), @TypeOf(q)) {
            return .{ .q = q };
        }
        user_id: chain.NumCol(scope, path, "user_id", i64, nullable) = .{},
        posts: chain.NumCol(scope, path, "posts", i64, nullable) = .{},
        top: chain.NumCol(scope, path, "top", @FieldType(schema.PostStats, "top"), nullable) = .{},
    };
}

/// 根上的 Big 引用
pub const big: Big("", "", false) = .{};

/// Big（派生实体，当 CTE 时叫 big）
pub fn Big(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.Big;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.big.as("x"), .{…})`（读 with(...) 的 CTE）
        pub fn as(_: @This(), comptime alias: []const u8) Big(alias, "", false) {
            return .{};
        }
        /// join 一条选出它的查询（派生表）：`.leftJoin(s.of(q), .{…})`
        pub fn of(_: @This(), q: anytype) chain.SubRef(@This(), @TypeOf(q)) {
            return .{ .q = q };
        }
        user_id: chain.NumCol(scope, path, "user_id", i64, nullable) = .{},
        amount: chain.NumCol(scope, path, "amount", @FieldType(schema.Big, "amount"), nullable) = .{},
    };
}

/// 根上的 Totals 引用
pub const totals: Totals("", "", false) = .{};

/// Totals（派生实体，当 CTE 时叫 totals）
pub fn Totals(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.Totals;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.totals.as("x"), .{…})`（读 with(...) 的 CTE）
        pub fn as(_: @This(), comptime alias: []const u8) Totals(alias, "", false) {
            return .{};
        }
        /// join 一条选出它的查询（派生表）：`.leftJoin(s.of(q), .{…})`
        pub fn of(_: @This(), q: anytype) chain.SubRef(@This(), @TypeOf(q)) {
            return .{ .q = q };
        }
        user_id: chain.NumCol(scope, path, "user_id", i64, nullable) = .{},
        total: chain.NumCol(scope, path, "total", @FieldType(schema.Totals, "total"), nullable) = .{},
    };
}

/// 根上的 Seq 引用
pub const seq: Seq("", "", false) = .{};

/// Seq（派生实体，当 CTE 时叫 seq）
pub fn Seq(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.Seq;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.seq.as("x"), .{…})`（读 with(...) 的 CTE）
        pub fn as(_: @This(), comptime alias: []const u8) Seq(alias, "", false) {
            return .{};
        }
        /// join 一条选出它的查询（派生表）：`.leftJoin(s.of(q), .{…})`
        pub fn of(_: @This(), q: anytype) chain.SubRef(@This(), @TypeOf(q)) {
            return .{ .q = q };
        }
        n: chain.NumCol(scope, path, "n", i64, nullable) = .{},
    };
}

/// 根上的 UpperUser 引用
pub const upper_user: UpperUser("", "", false) = .{};

/// UpperUser（派生实体，当 CTE 时叫 upper_user）
pub fn UpperUser(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.UpperUser;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.upper_user.as("x"), .{…})`（读 with(...) 的 CTE）
        pub fn as(_: @This(), comptime alias: []const u8) UpperUser(alias, "", false) {
            return .{};
        }
        /// join 一条选出它的查询（派生表）：`.leftJoin(s.of(q), .{…})`
        pub fn of(_: @This(), q: anytype) chain.SubRef(@This(), @TypeOf(q)) {
            return .{ .q = q };
        }
        id: chain.NumCol(scope, path, "id", i64, nullable) = .{},
        upper: chain.TextCol(scope, path, "upper", []const u8, nullable) = .{},
        age: chain.NumCol(scope, path, "age", ?i32, nullable) = .{},
    };
}

/// 根上的 RankedUser 引用
pub const ranked_user: RankedUser("", "", false) = .{};

/// RankedUser（派生实体，当 CTE 时叫 ranked_user）
pub fn RankedUser(comptime scope: []const u8, comptime path: []const u8, comptime nullable: bool) type {
    return struct {
        pub const Entity = schema.RankedUser;
        /// 带别名的引用，显式 join 用：`.innerJoin(refs.ranked_user.as("x"), .{…})`（读 with(...) 的 CTE）
        pub fn as(_: @This(), comptime alias: []const u8) RankedUser(alias, "", false) {
            return .{};
        }
        /// join 一条选出它的查询（派生表）：`.leftJoin(s.of(q), .{…})`
        pub fn of(_: @This(), q: anytype) chain.SubRef(@This(), @TypeOf(q)) {
            return .{ .q = q };
        }
        id: chain.NumCol(scope, path, "id", i64, nullable) = .{},
        rn: chain.NumCol(scope, path, "rn", i64, nullable) = .{},
    };
}
