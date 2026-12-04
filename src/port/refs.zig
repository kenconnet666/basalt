// 生成的，不要手改：实体变了跑 zig build gen-refs
const chain = @import("../orm/chain.zig");
const orm = @import("../orm/orm.zig");
const schema = @import("fixture.zig");

/// 根上的 Company 引用
pub const company: Company("", "", false) = .{};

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
    };
}

/// 根上的 User 引用
pub const user: User("", "", false) = .{};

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
        attrs: chain.Col(scope, path, "attrs", @FieldType(schema.User, "attrs"), nullable) = .{},
        created_at: chain.TimeCol(scope, path, "created_at", @FieldType(schema.User, "created_at"), nullable) = .{},
        /// 多对一 → Company
        pub fn company(_: @This()) Company(scope, orm.joinPath(path, "company"), true) {
            return .{};
        }
        /// 一对多 → Post
        pub fn posts(_: @This()) chain.ManyOf(schema.User, schema.Post, scope, path, "posts", Post(chain.innerScope(scope, path, "posts"), "", false)) {
            return .empty;
        }
        /// 一对多 → Role
        pub fn roles(_: @This()) chain.ManyOf(schema.User, schema.Role, scope, path, "roles", Role(chain.innerScope(scope, path, "roles"), "", false)) {
            return .empty;
        }
    };
}

/// 根上的 Post 引用
pub const post: Post("", "", false) = .{};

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
    };
}

/// 根上的 Comment 引用
pub const comment: Comment("", "", false) = .{};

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
        /// 一对多 → User
        pub fn users(_: @This()) chain.ManyOf(schema.Role, schema.User, scope, path, "users", User(chain.innerScope(scope, path, "users"), "", false)) {
            return .empty;
        }
    };
}

/// 根上的 UserRole 引用
pub const user_role: UserRole("", "", false) = .{};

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
    };
}

/// 根上的 Note 引用
pub const note: Note("", "", false) = .{};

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
/// AdultsUser 自己这张表：实体的 data_scope 里写条件用
pub const adults_user_self: AdultsUser(chain.self_scope, "", false) = .{};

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
        attrs: chain.Col(scope, path, "attrs", @FieldType(schema.FilledUser, "attrs"), nullable) = .{},
        created_at: chain.TimeCol(scope, path, "created_at", @FieldType(schema.FilledUser, "created_at"), nullable) = .{},
    };
}

/// 根上的 FilledPost 引用
pub const filled_post: FilledPost("", "", false) = .{};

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
        attrs: chain.Col(scope, path, "attrs", @FieldType(schema.FnItem, "attrs"), nullable) = .{},
    };
}

/// 根上的 Item 引用
pub const item: Item("", "", false) = .{};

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
/// GuardCustomer 自己这张表：实体的 data_scope 里写条件用
pub const guard_customer_self: GuardCustomer(chain.self_scope, "", false) = .{};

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
