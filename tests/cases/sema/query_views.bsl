// 视图（selfhost/front/sema/query_chain.bsl 的 view_to_query、query_select.bsl 的 expand_view）：带 @SqlView 的函数、
// 最后一个实参是 lambda 的调用就是声明一个视图；select(视图)、视图(行) 换成它的 lambda 的体
const Post = struct { id: i64, title: []const u8, user_id: i64 };
const User = struct { id: i64, name: []const u8 };

const SqlView = struct {};
const Shape = struct {};

fn View(E: type, R: type) type {
    return struct {
        pub const Entity = E;
        pub const Row = R;
    };
}

fn Rows(E: type, R: type) type {
    return struct {
        pub fn as_view(self: Rows(E, R)) View(E, R) {
            _ = self;
            return .{};
        }
        pub fn first(self: Rows(E, R)) R {
            _ = self;
            return undefined;
        }
    };
}

const Kind = enum { var_, field, int, bin };
const Op = enum { eq, gt };
const Node = struct { kind: Kind, a: u32 = 0, b: u32 = 0, n: i64 = 0, s: []const u8 = "", op: Op = .eq };
const Order = struct { node: u32, desc: bool = false };
const Tree = struct { nodes: []const Node, joins: []const u32, wheres: []const u32, orders: []const Order, select: []const u32 };

fn Src(E: type) type {
    return struct {
        pub const Entity = E;
        pub fn param(self: *const Src(E), v: $T) i64 {
            _ = self;
            return v as i64;
        }
        pub fn run_query(self: *const Src(E), tree: Tree, params: []const i64, f: Fn(E) $R) Rows(E, R) {
            _ = self;
            _ = tree;
            _ = params;
            _ = f;
            return .{};
        }
    };
}

@SqlView
fn view(E: type, shape: Shape) Src(E) {
    _ = shape;
    return .{};
}

fn upper(s: []const u8) []const u8 { // 体不止一句 return：翻不了
    const t = s;
    return t;
}

// 顶层的视图：值不用算，类型照查询查出来
const post_line = view(Post, |p| => .{ .title = p.title, .uid = p.user_id });
const wrapped = view(Post, |p| => .{ .id = p.id, .line = post_line(p) }); // 视图里用别的视图
const bad_field = view(Post, |p| => .{ .t = p.titel }); // #error(S012): Post has no field 'titel'
const bad_call = view(Post, |p| => .{ .t = upper(p.title) }); // #error(S002): this can't be translated to SQL: upper(p.title)

fn old_style(p: Post) struct { title: []const u8 } {
    return .{ .title = p.title };
}

pub fn main() void {
    const posts = Src(Post){};
    const users = Src(User){};
    const a = posts.select(post_line).first(); // 整个 select 就是视图
    const b = posts.where(|p| => p.id > 1).select(|p| => post_line(p)).first();
    const c = posts.select(|p| => .{ .id = p.id, .line = post_line(p) }).first(); // 当其中一项
    const d = posts.select(wrapped).first();
    const row: #TypeOf(post_line).Row = a; // 行的类型
    const local = view(User, |u| => .{ .name = u.name }); // 函数里声明的
    const e = users.select(local).first();
    const limit: i64 = 3;
    const f = users.select(limit).first(); // #error(S002): 'select' takes (|x| => …) or a view (query.view); this is not a view
    const g = users.select(post_line).first(); // #error(S002): this view is for rows of Post; the row here is User
    const h = posts.select(|p| => old_style(p)).first(); // #error(S002): a function that builds a row can't be selected; declare a view instead: 'const v = query.view(Schema, Entity, |p| => .{ … })'
    _ = b.title.len + c.line.title.len + d.line.uid as usize + row.title.len + e.name.len;
    _ = f;
    _ = g;
    _ = h;
    _ = bad_field;
    _ = bad_call;
}
