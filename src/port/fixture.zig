//! 移植自 easy-query-ts `packages/test/src/fixture.ts`（提交 817d60b）：各用例共用的实体、种子数据和实库环境。
//!
//! 和原版的对应：列名、表名、种子数据一致（字段用 snake_case）。原版里写在 Db 上的拦截器，这边是实体上的声明（用户定：
//! 规则写在实体上），所以只有某个用例要的规则写成同一张表的另一个实体（`Adults*`、`Filled*`）。
//! 扩展列类型的 t_ext 表跟着对应的批次加（docs/tests.md）。关系上的选项（原版另写一份 schema 的 relation-filter）
//! 直接加在同一个实体上（rich_posts、acme）。
//!
//! 实库：环境变量 BASALT_PG_URL（zig build test-sql 从 .local/db.env 读来），没有就跳过。表建在 basalt_port schema 里，
//! 第一次用时重建；每个用例开头清空全部表、主键从 1 起（同原版「每个用例一个新库」）。

const std = @import("std");
const orm = @import("../orm/orm.zig");
const sql = @import("../orm/sql.zig");
const postgres = @import("../orm/postgres.zig");
const chain = @import("../orm/chain.zig");
const testing = @import("../orm/testing.zig");
const refs = @import("refs.zig");

const Allocator = std.mem.Allocator;

// ───────── 实体 ─────────

pub const Company = struct {
    id: i64,
    name: []const u8,

    pub const table = "t_company";
    pub const relations = .{
        .users = orm.many(User, .id, .company_id),
        // 直达关系：公司经员工到帖子
        .posts = orm.pathMany(Post, .{ .users, .posts }),
        .comments = orm.pathMany(Comment, .{ .users, .posts, .comments }),
    };
};

pub const Attrs = struct { tags: []const []const u8 = &.{} };

pub const User = struct {
    id: i64,
    name: []const u8,
    age: ?i32,
    company_id: ?i64,
    attrs: Attrs,
    created_at: orm.DateTime,

    pub const table = "t_user";
    pub const relations = .{
        .company = orm.one(Company, .company_id, .id),
        .posts = orm.many(Post, .id, .user_id),
        .roles = orm.manyToMany(Role, .{ .through = UserRole, .from = .id, .through_from = .user_id, .through_to = .role_id, .to = .id }),
        .latest_post = orm.oneOfMany(Post, .posts, .{ .order = .{refs.post_self.id.desc()} }),
        // 有共同角色的人（含自己）
        .peers = orm.pathMany(User, .{ .roles, .users }),
        // 任意条件的关系：本人的大额帖子
        .big_posts = orm.manyOn(Post, .{ refs.post_self.user_id.eq(refs.user_owner.id), refs.post_self.amount.gt("100") }),
        // relation-filter.test.ts：关系上固定的条件（大额的帖子、只认 acme 这家公司）
        .rich_posts = orm.many(Post, .id, .user_id).with(.{ .where = .{refs.post_self.amount.gt("100")} }),
        .acme = orm.one(Company, .company_id, .id).with(.{ .where = .{refs.company_self.name.eq("acme")} }),
    };
    // computed.test.ts：计算属性（生成的引用上是 u.label() 这样的方法）
    pub const computed = struct {
        pub fn label(u: anytype) @TypeOf(chain.text("{}#{}", .{ u.name, u.id })) {
            return chain.text("{}#{}", .{ u.name, u.id });
        }
        pub fn stage(u: anytype) @TypeOf(chain.caseWhen(.{ .{ u.age.ge(18), "成年" }, .{ u.age.isNull(), "未知" } }, "未成年")) {
            return chain.caseWhen(.{ .{ u.age.ge(18), "成年" }, .{ u.age.isNull(), "未知" } }, "未成年");
        }
        pub fn post_count(u: anytype) chain.CountOf(@TypeOf(u.posts())) {
            return u.posts().count();
        }
        pub fn company_name(u: anytype) @TypeOf(u.company().name) {
            return u.company().name;
        }
    };
};

pub const Amount = orm.Decimal(12, 2);

pub const Post = struct {
    id: i64,
    user_id: i64,
    title: []const u8,
    amount: Amount,

    pub const table = "t_post";
    pub const relations = .{
        .user = orm.one(User, .user_id, .id),
        .comments = orm.many(Comment, .id, .post_id),
        .company = orm.pathOne(Company, .{ .user, .company }),
        // 任意条件的多对一：作者（等同 user）
        .author = orm.oneOn(User, .{refs.user_self.id.eq(refs.post_owner.user_id)}),
    };
};

pub const Comment = struct {
    id: i64,
    post_id: i64,
    body: []const u8,

    pub const table = "t_comment";
    pub const relations = .{
        .post = orm.one(Post, .post_id, .id),
    };
};

/// 多对多：角色，经 UserRole 中间表与用户相连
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
    pub const primary_key = .{ .user_id, .role_id };
};

/// 复合主键：成员以 (tenant_id, id) 为主键；笔记按这一对列引用成员（复合外键）
pub const Member = struct {
    tenant_id: i32,
    id: i32,
    name: []const u8,

    pub const table = "t_member";
    pub const primary_key = .{ .tenant_id, .id };
    pub const generated = .{};
    pub const relations = .{
        .notes = orm.many(Note, .{ .tenant_id, .id }, .{ .tenant_id, .member_id }),
    };
};

pub const Note = struct {
    id: i64,
    tenant_id: i32,
    member_id: i32,
    body: []const u8,

    pub const table = "t_note";
};

/// 自关联的树：部门的上级是另一个部门（descendantsOf、ancestorsOf、toTree 的用例）
pub const Dept = struct {
    id: i64,
    parent_id: ?i64,
    name: []const u8,

    pub const table = "t_dept";
    pub const generated = .{};
    pub const tree = .{ .parent = .parent_id };
    pub const relations = .{
        .parent = orm.one(Dept, .parent_id, .id),
        .children = orm.many(Dept, .id, .parent_id),
    };
};

/// 凯撒位移 13：确定性的「加密」，测透明加解密用。列类型自己声明编解码（orm/types.zig 的约定），
/// 库里存密文；和同类型的值比较时参数也先加密
pub const Secret = struct {
    text: []const u8,

    pub const column_type = .{ .postgres = "text", .mysql = "varchar(255)" };

    pub fn toSql(s: Secret, arena: Allocator) !orm.Value {
        return .{ .text = try rot13(arena, s.text) };
    }

    pub fn fromSql(v: orm.Value, arena: Allocator) !Secret {
        if (v != .text) return error.TypeMismatch;
        return .{ .text = try rot13(arena, v.text) };
    }

    /// 条件里和文字比：参数也加密（eq 比密文）
    pub fn acceptsOperand(comptime V: type) bool {
        return orm.isString(V);
    }

    pub fn encodeOperand(arena: Allocator, v: orm.Value, _: orm.Pattern) anyerror!orm.Value {
        return if (v == .text) .{ .text = try rot13(arena, v.text) } else v;
    }

    fn rot13(arena: Allocator, s: []const u8) ![]const u8 {
        const out = try arena.dupe(u8, s);
        for (out) |*ch| ch.* = switch (ch.*) {
            'a'...'z' => 'a' + (ch.* - 'a' + 13) % 26,
            'A'...'Z' => 'A' + (ch.* - 'A' + 13) % 26,
            else => ch.*,
        };
        return out;
    }
};

pub const DocStatus = enum { draft, published };

/// 用到全部列规则的实体：逻辑删除（布尔列）、乐观锁、插入时的默认值、更新时填值、库里的默认值、枚举、透明加密、只插入的列
pub const Doc = struct {
    id: i64,
    title: []const u8,
    status: DocStatus,
    deleted: bool,
    version: i32,
    created_by: []const u8,
    token: []const u8,
    updated_at: ?orm.DateTime,
    secret: Secret,

    pub const table = "t_doc";
    pub const soft_delete = "deleted";
    pub const optimistic_lock = .version;
    pub const insert_only = .{.created_by};
    pub const db_defaults = .{ .status = "'draft'" };
    pub const on_insert = .{ .token = defaultToken };
    pub const on_update = .{ .updated_at = touchedAt };

    fn defaultToken() []const u8 {
        return "tok";
    }

    fn touchedAt() orm.DateTime {
        return orm.DateTime.parse("2026-05-06T07:08:09.000Z") catch unreachable;
    }
};

// 原版写在 Db 上、只给一个用例用的拦截器：这边是同一组表的另一组实体，规则写在实体上。

/// suite.ts「applies filters to the root, joins, subqueries, toList and writes」的 adults 拦截器：只看成年用户
pub const AdultsUser = struct {
    id: i64,
    name: []const u8,
    age: ?i32,
    company_id: ?i64,

    pub const table = "t_user";
    pub const data_scope = .{refs.adults_user_self.age.ge(18)};
    pub const relations = .{
        .posts = orm.many(AdultsPost, .id, .user_id),
    };
};

pub const AdultsPost = struct {
    id: i64,
    user_id: i64,
    title: []const u8,

    pub const table = "t_post";
    pub const relations = .{
        .user = orm.one(AdultsUser, .user_id, .id),
    };
};

pub const AdultsCompany = struct {
    id: i64,
    name: []const u8,

    pub const table = "t_company";
    pub const relations = .{
        .users = orm.many(AdultsUser, .id, .company_id),
    };
};

/// suite.ts「fills values before insert and update」：插入时没给 age 就填 1
pub const FilledUser = struct {
    id: i64,
    name: []const u8,
    age: ?i32,
    company_id: ?i64,
    attrs: Attrs,
    created_at: orm.DateTime,

    pub const table = "t_user";
    pub const on_insert = .{ .age = defaultAge };

    fn defaultAge() i32 {
        return 1;
    }
};

/// 同上：更新时把 title 写成 touched（原版的 touch('title', …)）
pub const FilledPost = struct {
    id: i64,
    user_id: i64,
    title: []const u8,
    amount: Amount,

    pub const table = "t_post";
    pub const on_update = .{ .title = touched };

    fn touched() []const u8 {
        return "touched";
    }
};

/// pg/test/functions.test.ts：JSON 列上的 PG 函数（数据用 SQL 写进去，键有哪些由用例控制）
pub const FnItem = struct {
    id: i32,
    name: []const u8,
    attrs: FnAttrs,

    pub const table = "t_fn_item";
    pub const generated = .{};
};

pub const FnAttrs = struct { a: ?i64 = null, b: ?i64 = null, c: ?i64 = null };

/// pg/test/pglite-types.test.ts：小数、日期、时刻列，参数在 CASE、GROUP BY 里的类型
pub const Item = struct {
    id: i32,
    name: []const u8,
    price: orm.Decimal(10, 2),
    stock: i32,
    day: orm.Date,
    at: orm.DateTime,

    pub const table = "t_item";
    pub const generated = .{};
};

// packages/test/test 下的文件自己定义的实体（只断言 SQL 文字，不在实库上用）。

/// sqlite.tenant.test.ts：租户条件
pub const TenantOrder = struct {
    id: i64,
    tenant_id: i32,
    customer_id: i32,

    pub const table = "t_order";
    pub const tenant = .tenant_id;
    pub const relations = .{
        .customer = orm.one(TenantCustomer, .customer_id, .id),
    };
};

pub const TenantCustomer = struct {
    id: i32,
    tenant_id: i32,
    name: []const u8,

    pub const table = "t_customer";
    pub const generated = .{};
    pub const tenant = .tenant_id;
    pub const relations = .{
        .orders = orm.many(TenantOrder, .id, .customer_id),
    };
};

/// interceptor-toggles.test.ts：租户、布尔软删除，和只给改、删加的条件（原版的 writeGuard 拦截器）
pub const GuardCustomer = struct {
    id: i32,
    tenant_id: i32,
    owner_id: i32,
    deleted: bool,

    pub const table = "t_guard_customer";
    pub const generated = .{};
    pub const tenant = .tenant_id;
    pub const soft_delete = "deleted";
    pub const data_scope = .{
        .select = .{},
        .update = .{refs.guard_customer_self.owner_id.gt(0)},
        .delete = .{refs.guard_customer_self.owner_id.gt(0)},
    };
};

/// interceptor-toggles.test.ts：默认关着、按需打开的数据权限（原版的 dataScope 拦截器，enabled: false）
pub const ScopedCustomer = struct {
    id: i32,
    tenant_id: i32,
    owner_id: i32,
    deleted: bool,

    pub const table = "t_guard_customer";
    pub const tenant = .tenant_id;
    pub const soft_delete = "deleted";
    pub const data_scope = .{ .select = .{refs.scoped_customer_self.owner_id.eq(42)}, .opt_in = true };
    pub const relations = .{
        .orders = orm.many(GuardOrder, .id, .customer_id),
    };
};

pub const GuardOrder = struct {
    id: i32,
    tenant_id: i32,
    customer_id: i32,
    deleted: bool,

    pub const table = "t_guard_order";
    pub const generated = .{};
    pub const tenant = .tenant_id;
    pub const soft_delete = "deleted";
};

/// relation-on.test.ts：逗号分隔存的书号、路径存的部门树（任意条件的关系）
pub const Reader = struct {
    id: i32,
    name: []const u8,
    book_ids: []const u8,

    pub const table = "t_reader";
    pub const generated = .{};
    pub const relations = .{
        .books = orm.manyOn(CsvBook, .{refs.csv_book_self.id.inCsv(refs.reader_owner.book_ids)}),
    };
};

pub const CsvBook = struct {
    id: i32,
    title: []const u8,

    pub const table = "t_csv_book";
    pub const generated = .{};
    pub const relations = .{
        .readers = orm.manyOn(Reader, .{refs.csv_book_owner.id.inCsv(refs.reader_self.book_ids)}),
    };
};

pub const PathDept = struct {
    id: i32,
    path: []const u8,
    name: []const u8,

    pub const table = "t_path_dept";
    pub const generated = .{};
    pub const relations = .{
        // 全部下级：路径以我的路径开头（不含自己）
        .descendants = orm.manyOn(PathDept, .{ refs.path_dept_self.path.startsWith(refs.path_dept_owner.path), refs.path_dept_self.id.ne(refs.path_dept_owner.id) }),
        .parent = orm.oneOn(PathDept, .{ refs.path_dept_owner.path.startsWith(refs.path_dept_self.path), refs.path_dept_self.path.length().eq(refs.path_dept_owner.path.length().minus(2)) }),
    };
};

/// relation-options.test.ts：required、关系上关掉软删除、关联键是空串
pub const Org = struct {
    id: i32,
    name: []const u8,
    deleted: bool,

    pub const table = "t_org";
    pub const generated = .{};
    pub const soft_delete = "deleted";
};

pub const Staff = struct {
    id: i32,
    name: []const u8,
    org_id: ?i32,
    // 外部系统的编码，没填时是空串
    code: []const u8,

    pub const table = "t_staff";
    pub const generated = .{};
    pub const relations = .{
        .org = orm.one(Org, .org_id, .id),
        // 一定有所属机构：内连接，列不可空
        .required_org = orm.one(Org, .org_id, .id).with(.{ .required = true }),
        // 已删除的机构也要显示名字
        .any_org = orm.one(Org, .org_id, .id).with(.{ .without = .{.soft_delete} }),
        .badges = orm.many(StaffBadge, .code, .staff_code),
    };
};

pub const StaffBadge = struct {
    id: i32,
    staff_code: []const u8,
    label: []const u8,

    pub const table = "t_staff_badge";
    pub const generated = .{};
};

/// one-of-many.test.ts：对多导航里取一条当一对一（最新的书、最贵的书）
pub const Author = struct {
    id: i32,
    name: []const u8,

    pub const table = "t_author";
    pub const generated = .{};
    pub const relations = .{
        .books = orm.many(Book, .id, .author_id),
        .latest_book = orm.oneOfMany(Book, .books, .{ .order = .{refs.book_self.year.desc()} }),
        .newest_row = orm.oneOfMany(Book, .books, .{ .order = .{refs.book_self.id.desc()} }),
        .priciest_book = orm.oneOfMany(Book, .books, .{ .order = .{refs.book_self.price.desc()} }),
        .latest_published = orm.oneOfMany(Book, .books, .{ .order = .{refs.book_self.year.desc()}, .where = .{refs.book_self.published.eq(true)} }),
    };
};

pub const Book = struct {
    id: i32,
    author_id: i32,
    title: []const u8,
    price: i32,
    year: i32,
    published: bool,

    pub const table = "t_book";
    pub const generated = .{};
    pub const relations = .{
        .author = orm.one(Author, .author_id, .id),
        .shelves = orm.many(Shelf, .id, .book_id),
        .lowest_shelf = orm.oneOfMany(Shelf, .shelves, .{ .order = .{refs.shelf_self.floor} }),
    };
};

pub const Shelf = struct {
    id: i32,
    book_id: i32,
    floor: i32,

    pub const table = "t_shelf";
    pub const generated = .{};
};

/// suite.ts「inserts from a query」：帖子的副本表（原版用 mapTables 把 Post 映射到副本表，这边是另一个实体）
pub const PostCopy = struct {
    id: i64,
    user_id: i64,
    title: []const u8,
    amount: Amount,

    pub const table = "t_post_copy";
    pub const generated = .{};
};

/// guards.test.ts：库里生成的插入值、软删除时一并写删除人、可分段的加密列
pub const Ticket = struct {
    id: i32,
    code: []const u8,
    title: []const u8,
    deleted: bool,
    deleted_by: ?[]const u8,
    note: ?TicketNote,

    pub const table = "t_ticket";
    pub const soft_delete = "deleted";
    pub const on_insert = .{ .code = orm.raw("'T-' || floor(random() * 1000)::int") };
    pub const on_delete = .{ .deleted_by = orm.ctx(.user) };
};

/// Ticket.note 的密钥在用例里登记（port_note）
pub const TicketNote = orm.Encrypted(.{ .key = "port_note", .searchable = true });

pub const Tag = struct {
    id: i32,
    name: []const u8,

    pub const table = "t_tag";
};

/// changes.test.ts：自定义版本规则（文字版本 r0、r1 …）
pub const VNote = struct {
    id: i32,
    body: []const u8,
    rev: []const u8,

    pub const table = "t_vnote";
    pub const optimistic_lock = .{ .field = .rev, .initial = firstRev, .next = nextRev };

    /// 下一个版本号（原版的 next: () => `r${++n}`）；测试是单线程跑的
    pub var rev_counter: u32 = 0;
    var rev_buf: [16]u8 = undefined;

    fn firstRev() []const u8 {
        return "r0";
    }

    fn nextRev() []const u8 {
        rev_counter += 1;
        return std.mem.print(&rev_buf, "r{d}", .{rev_counter}) catch unreachable;
    }
};

/// write-regressions.test.ts：关联列不是主键的关系（书按作者名关联）
pub const NamedAuthor = struct {
    id: i32,
    name: []const u8,

    pub const table = "t_named_author";
    pub const relations = .{
        .books = orm.many(NamedBook, .name, .author_name),
    };
};

pub const NamedBook = struct {
    id: i32,
    author_name: []const u8,
    title: []const u8,

    pub const table = "t_named_book";
};

// ───────── P5：列类型 ─────────

/// pg/test/arrays.ts：各种元素类型的数组列
pub const Article = struct {
    id: i32,
    tags: orm.Array([]const u8),
    scores: orm.Array(?i32),
    days: orm.Array(orm.Date),
    stamps: orm.Array(orm.DateTime),
    bigs: orm.Array(i64),
    prices: orm.Array(orm.Decimal(10, 2)),
    uuids: ?orm.Array(orm.Uuid),

    pub const table = "t_article";
    pub const generated = .{};
};

/// suite.ts「extension column types」：定点小数、64 位整数、日期、不带时区的日期时间、时刻、一天里的时间、二进制
pub const Ext = struct {
    id: i64,
    amount: orm.Decimal(20, 2),
    big: i64,
    day: orm.Date,
    starts_at: orm.LocalDateTime,
    at: orm.DateTime,
    clock: orm.Time,
    raw: orm.Bytes,

    pub const table = "t_ext";
};

/// suite.ts「JSON edits」
pub const Settings = struct {
    theme: []const u8,
    profile: ?struct { name: ?[]const u8 = null, level: ?i64 = null } = null,
    tags: []const []const u8 = &.{},
};

pub const Pref = struct {
    id: i32,
    settings: Settings,

    pub const table = "t_jpref";
    pub const generated = .{};
};

pub const OrderBody = struct {
    items: []const struct { sku: []const u8, qty: i64 } = &.{},
    meta: ?struct { lines: ?[]const struct { sku: []const u8 } = null } = null,
};

pub const JOrder = struct {
    id: i32,
    body: OrderBody,

    pub const table = "t_jorder";
    pub const generated = .{};
};

/// json-functions.test.ts
pub const Extra = struct {
    code: []const u8,
    success: bool,
    profile: struct { age: i64, tags: []const []const u8 },
    items: []const struct { name: []const u8, qty: i64 },
};

pub const Topic = struct {
    id: i32,
    extra: Extra,

    pub const table = "t_topic_json";
};

/// json-schema.test.ts：JSON 列的类型自己校验（原版是 Standard Schema / zod）
pub const Profile = struct {
    tags: []const []const u8,
    level: i64,

    pub fn validate(p: Profile) !void {
        if (p.level < 0) return error.InvalidLevel;
    }
};

pub const Account = struct {
    id: i64,
    profile: Profile,

    pub const table = "t_account";
};

/// crypto.test.ts：AES 可分段、SM4 不可分段（密钥在用例里登记）
pub const SecretUser = struct {
    id: i32,
    phone: orm.Encrypted(.{ .key = "port_phone", .searchable = true }),
    id_card: orm.Encrypted(.{ .key = "port_id_card" }),

    pub const table = "t_secret_user";
    pub const generated = .{};
};

/// 加密列用到的密钥（同 crypto.test.ts 的 key / iv）：用到加密列的用例开头登记
pub fn registerKeys() !void {
    const key = "1234567890abcdef";
    const iv = "fedcba0987654321";
    try orm.crypto.setKey("port_phone", .{ .alg = .aes, .key = key, .iv = iv });
    try orm.crypto.setKey("port_id_card", .{ .alg = .sm4, .key = key, .iv = iv });
    try orm.crypto.setKey("port_note", .{ .alg = .aes, .key = key ++ key, .iv = iv });
}

/// sql-convert.test.ts：库里存成大写的十六进制，读写都由库里的函数转换
pub const Contact = struct {
    id: i32,
    name: []const u8,
    phone: []const u8,

    pub const table = "t_contact";
    pub const unique = .{.{.name}};
    pub const sql_convert = .{ .phone = .{
        .read = "convert_from(decode({}, 'hex'), 'UTF8')",
        .write = "upper(encode(convert_to({}, 'UTF8'), 'hex'))",
    } };
};

/// embed.test.ts：值对象（几列合成一个嵌套的结构体），里面再嵌一层（换了前缀）、改了列名的
pub const Shop = struct {
    id: i32,
    name: []const u8,
    address: Address,
    contact: ShopContact,

    pub const table = "t_shop";
    pub const embedded = .{ .address = .{}, .contact = .{} };
    pub const relations = .{
        .orders = orm.many(ShopOrder, .id, .shop_id),
    };
};

pub const Address = struct {
    province: []const u8,
    city: []const u8,
    street: ?[]const u8 = null,
    geo: Geo,

    pub const embedded = .{ .geo = .{ .prefix = "geo_" } };
};

pub const Geo = struct { lat: f64, lng: f64 };

/// 里面全都可空；子列改了名（tel）
pub const ShopContact = struct {
    phone: ?[]const u8 = null,

    pub const column_names = .{ .phone = "tel" };
};

pub const ShopOrder = struct {
    id: i32,
    shop_id: i32,

    pub const table = "t_shop_order";
    pub const relations = .{
        .shop = orm.one(Shop, .shop_id, .id),
    };
};

/// suite.ts「uuid, unsigned and native enum columns」：uuid 主键（插入时生成 v7）、原生枚举（建删表由用例自己做）
pub const Level = enum {
    low,
    mid,
    high,
    pub const pg_type = "eqts_level";
};

pub const Token = struct {
    id: orm.Uuid,
    owner: ?orm.Uuid,
    hits: i64,
    level: Level,

    pub const table = "t_token";
    pub const on_insert = .{ .id = newId };

    fn newId() orm.Uuid {
        return orm.Uuid.v7(std.testing.io);
    }
};

/// suite.ts「generated columns and index kinds」：库里算的列、表达式索引、部分索引（建删表由用例自己做）
pub const Line = struct {
    id: i32,
    sku: []const u8,
    qty: i32,
    price: i32,
    total: i32,

    pub const table = "t_gline";
    pub const generated = .{};
    pub const lengths = .{ .sku = 40 };
    pub const db_generated = .{ .total = "qty * price" };
    pub const indexes = .{
        .{ .name = "t_gline_lower_sku_idx", .expressions = .{"lower(sku)"} },
        .{ .name = "t_gline_live_idx", .columns = .{.sku}, .where = "qty > 0" },
    };
};

/// 建表 / 同步的用例自己建删的表：不在开头统一建、不在每个用例开头清空
const manual_ddl = [_][]const u8{ "t_token", "t_gline" };

/// brand.check.ts：带品牌的主键、外键（非穷尽的枚举就是新类型，库里是整数）
pub const CustomerId = enum(i64) { _ };
pub const OrderId = enum(i64) { _ };

pub const BCustomer = struct {
    id: CustomerId,
    name: []const u8,

    pub const table = "t_bcustomer";
    pub const relations = .{
        .orders = orm.many(BOrder, .id, .customer_id),
    };
};

pub const BOrder = struct {
    id: OrderId,
    customer_id: CustomerId,
    /// 没打品牌的列
    seller_id: i64,

    pub const table = "t_border";
    pub const relations = .{
        .customer = orm.one(BCustomer, .customer_id, .id),
    };
};

/// union.test.ts：多态实体（一张表存银行卡、微信两种付款，判别列 kind）
pub const PayKind = enum { card, wechat };

pub const Payment = struct {
    id: i32,
    amount: Amount,
    kind: PayKind,
    card_no: ?[]const u8,
    holder: ?[]const u8,
    open_id: ?[]const u8,

    pub const table = "t_payment";
    pub const variants = orm.variants(.kind, PaymentRow);
};

/// 按判别列收窄的行：每种子类型用到的列，在这种里不可空的写非可空（id 给默认值：插入时不写自增列）
pub const PaymentRow = union(PayKind) {
    card: struct { id: i32 = 0, amount: Amount, card_no: []const u8, holder: ?[]const u8 },
    wechat: struct { id: i32 = 0, amount: Amount, open_id: []const u8 },
};

// ───────── 派生实体：子查询 / UNION / CTE 的行（后做的那组）─────────

/// 每篇帖子在作者里的金额名次（按窗口结果过滤）
pub const TopPost = struct {
    id: i64,
    user_id: i64,
    rn: i64,
    pub const derived = "top_post";
};

pub const PostId = struct {
    id: i64,
    pub const derived = "post_id";
};

/// UNION 的行
pub const NameRow = struct {
    name: []const u8,
    pub const derived = "name_row";
};

pub const NameAge = struct {
    name: []const u8,
    age: ?i32,
    pub const derived = "name_age";
};

/// 按作者分组的统计（join 一个子查询）
pub const PostStats = struct {
    user_id: i64,
    posts: i64,
    top: ?Amount,
    pub const derived = "post_stats";
};

/// CTE：大于 1 元的帖子，再按作者求和
pub const Big = struct {
    user_id: i64,
    amount: Amount,
    pub const derived = "big";
};

pub const Totals = struct {
    user_id: i64,
    total: ?Amount,
    pub const derived = "totals";
};

/// 递归 CTE 的序列
pub const Seq = struct {
    n: i64,
    pub const derived = "seq";
};

/// performance.test.ts：条件穿透的两种子查询
pub const UpperUser = struct {
    id: i64,
    upper: []const u8,
    age: ?i32,
    pub const derived = "upper_user";
};

pub const RankedUser = struct {
    id: i64,
    rn: i64,
    pub const derived = "ranked_user";
};

// ───────── 实库环境 ─────────

/// 一个用例的环境：连接池（search_path 是 basalt_port）和一个 arena（结果、字符串都在里面，用例结束一起释放）。
/// 连接池是整个测试进程共用的（每个用例新建一个要重新认证 4 条连接，整套慢一倍多），用例结束不关
pub const Env = struct {
    db: *postgres.Db,
    arena_state: std.heap.ArenaAllocator,

    pub fn arena(env: *Env) Allocator {
        return env.arena_state.allocator();
    }

    pub fn deinit(env: *Env) void {
        env.arena_state.deinit();
    }

    /// 直接执行一句不带参数的 SQL（建表、清表、把坏数据写进库里这类测试准备）
    pub fn exec(env: *Env, text: []const u8) !void {
        _ = try env.db.pool.exec(text, .{});
    }
};

/// 只断言 SQL 文字的用例：按 PG 渲染（ctx 是执行器的上下文，租户等从这里取值），比较 SQL 和参数。
/// 移植的用例只做 PG（用户定），不渲染 MySQL
pub fn expectSql(q: anytype, ctx: anytype, expected: []const u8, params: []const orm.Value) !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var fake: testing.FakeDb = .{};
    const st = try q.render(fake.with(ctx), arena_state.allocator());
    try std.testing.expectEqualStrings(expected, st.sql);
    try std.testing.expectEqualDeep(params, st.params);
}

/// 记下执行过的语句的执行器（原版的 TestEnv.statements）：包着连接池，语句文字在调用给的 arena 里
pub const Recorder = struct {
    db: *postgres.Db,
    statements: std.ArrayList([]const u8) = .empty,
    /// 每句的参数（和 statements 一一对应）
    params: std.ArrayList([]const orm.Value) = .empty,

    pub const dialect = postgres.Db.dialect;

    pub fn query(r: *Recorder, arena: Allocator, text: []const u8, params: []const orm.Value) ![]const []const orm.Value {
        try r.statements.append(arena, text);
        try r.params.append(arena, params);
        return r.db.query(arena, text, params);
    }

    pub fn exec(r: *Recorder, arena: Allocator, text: []const u8, params: []const orm.Value) !u64 {
        try r.statements.append(arena, text);
        try r.params.append(arena, params);
        return r.db.exec(arena, text, params);
    }
};

/// 建的表：同一张表只建一次（变体实体共用表），按声明顺序
const tables = blk: {
    @setEvalBranchQuota(20_000);
    var out: []const type = &.{};
    for (@typeInfo(@This()).@"struct".decl_names) |name| {
        const E = @field(@This(), name);
        if (@TypeOf(E) != type or @typeInfo(E) != .@"struct" or !@hasDecl(E, "table")) continue;
        const manual = for (manual_ddl) |m| {
            if (std.mem.eql(u8, m, E.table)) break true;
        } else false;
        if (manual) continue;
        const seen = for (out) |T| {
            if (std.mem.eql(u8, T.table, E.table)) break true;
        } else false;
        if (!seen) out = out ++ &[_]type{E};
    }
    break :blk out;
};

const truncate_all = blk: {
    var s: []const u8 = "TRUNCATE ";
    for (tables, 0..) |E, i| s = s ++ (if (i > 0) ", " else "") ++ E.table;
    break :blk s ++ " RESTART IDENTITY";
};

/// 整个测试进程共用的连接池：第一次用时连上、重建 schema 和表，进程结束时随进程释放。
/// 分配在 smp_allocator 上：放在 testing.allocator 上会被第一个用例当成泄漏
var shared: ?postgres.Db = null;

fn sharedDb() !*postgres.Db {
    if (shared) |*db| return db;
    const gpa = std.heap.smp_allocator;
    const url = std.testing.environ.getAlloc(gpa, "BASALT_PG_URL") catch |err| switch (err) {
        error.EnvironmentVariableMissing => return error.SkipZigTest,
        else => return err,
    };
    defer gpa.free(url);
    var startup = std.StringHashMap([]const u8).init(gpa);
    defer startup.deinit();
    try startup.put("search_path", "basalt_port");
    // 并发事务的用例要几条连接同时开着
    var db = try postgres.Db.initUri(std.testing.io, gpa, url, .{ .size = 4, .auth = .{ .startup_parameters = startup } });
    errdefer db.deinit();
    _ = try db.pool.exec("DROP SCHEMA IF EXISTS basalt_port CASCADE", .{});
    _ = try db.pool.exec("CREATE SCHEMA basalt_port", .{});
    inline for (tables) |E| _ = try db.pool.exec(orm.ddl.createTable(E, .postgres), .{});
    shared = db;
    return &shared.?;
}

/// 空库（表都在、都是空的、主键从 1 起）。没有连接串时 error.SkipZigTest
pub fn open() !Env {
    const db = try sharedDb();
    _ = try db.pool.exec(truncate_all, .{});
    return .{ .db = db, .arena_state = .init(std.testing.allocator) };
}

/// 两家公司、三个用户（一个没有公司）、四篇帖子、两条评论（同 fixture.ts 的 seed）
pub fn seeded() !Env {
    var env = try open();
    errdefer env.deinit();
    const db = env.db;
    const arena = env.arena();
    const acme = try chain.insert(Company).values(.{ .name = "acme" }).returnId(db, arena);
    _ = try chain.insert(Company).values(.{ .name = "globex" }).execute(db, arena);
    const t = try orm.DateTime.parse("2026-01-02T03:04:05.006Z");
    const alice = try chain.insert(User).values(.{ .name = "alice", .age = @as(?i32, 30), .company_id = @as(?i64, acme), .attrs = Attrs{ .tags = &.{"vip"} }, .created_at = t }).returnId(db, arena);
    const bob = try chain.insert(User).values(.{ .name = "bob", .age = @as(?i32, null), .company_id = @as(?i64, acme), .attrs = Attrs{}, .created_at = t }).returnId(db, arena);
    _ = try chain.insert(User).values(.{ .name = "carol", .age = @as(?i32, 17), .company_id = @as(?i64, null), .attrs = Attrs{}, .created_at = t }).execute(db, arena);
    const posts = [_]struct { user_id: i64, title: []const u8, amount: Amount }{
        .{ .user_id = alice, .title = "orm tips", .amount = try Amount.parse("10.50") },
        .{ .user_id = alice, .title = "sql 100%", .amount = try Amount.parse("2000.00") },
        .{ .user_id = bob, .title = "orm_v2", .amount = try Amount.parse("1.25") },
        .{ .user_id = bob, .title = "hello", .amount = try Amount.parse("3.00") },
    };
    _ = try chain.insert(Post).values(@as([]const @TypeOf(posts[0]), &posts)).execute(db, arena);
    const comments = [_]struct { post_id: i64, body: []const u8 }{ .{ .post_id = 1, .body = "nice" }, .{ .post_id = 1, .body = "thanks" } };
    _ = try chain.insert(Comment).values(@as([]const @TypeOf(comments[0]), &comments)).execute(db, arena);
    return env;
}

/// 多对多的用例用：alice 是 admin + dev，bob 是 dev，carol 没有角色（同 suite.ts 的 withRoles）
pub fn withRoles() !Env {
    var env = try seeded();
    errdefer env.deinit();
    const roles = [_]struct { name: []const u8 }{ .{ .name = "admin" }, .{ .name = "dev" }, .{ .name = "ops" } };
    _ = try chain.insert(Role).values(@as([]const @TypeOf(roles[0]), &roles)).execute(env.db, env.arena());
    const links = [_]UserRole{ .{ .user_id = 1, .role_id = 1 }, .{ .user_id = 1, .role_id = 2 }, .{ .user_id = 2, .role_id = 2 } };
    _ = try chain.insert(UserRole).values(@as([]const UserRole, &links)).execute(env.db, env.arena());
    return env;
}
