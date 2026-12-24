// 查询值只在写它的函数里有效（用户 2026-12-24 定：查询值借用；selfhost/front/sema/reach.bsl 的 escaping_local 按 hir.Keeps 走）：
// 它的参数、连接的源、子查询都指回写这条链的函数；返回出去、存到外面照 S031 报。参数传进来的查询值借的是调用方的，能返回
const Post = struct { id: i64, title: []const u8, user_id: i64 };

const Kind = enum { var_, field, int, bin, param };
const Op = enum { eq, gt };
const Node = struct { kind: Kind, a: u32 = 0, b: u32 = 0, n: i64 = 0, s: []const u8 = "", op: Op = .eq };
const Order = struct { node: u32, desc: bool = false };
const Tree = struct { nodes: []const Node, joins: []const u32, wheres: []const u32, orders: []const Order, select: []const u32 };

// 查询值：带 Row，自己也是数据源（能接着查）
fn Rows(R: type) type {
    return struct {
        pub const Entity = R;
        pub const Row = R;
        params: []const i64 = &.{},
        limit: u64 = 0,

        pub fn param(self: *const Rows(R), v: $T) i64 {
            _ = self;
            return v as i64;
        }
        pub fn run_query(self: *const Rows(R), tree: Tree, params: []const i64, f: Fn(R) $R2) Rows(R2) {
            _ = self;
            _ = tree;
            _ = f;
            return .{ .params = params };
        }
        pub fn take(self: Rows(R), n: u64) Rows(R) {
            var q = self;
            q.limit = n;
            return q;
        }
        pub fn count(self: *const Rows(R)) usize {
            return self.params.len;
        }
    };
}

fn Src(E: type) type {
    return struct {
        pub const Entity = E;
        pub fn param(self: *const Src(E), v: $T) i64 {
            _ = self;
            return v as i64;
        }
        pub fn run_query(self: *const Src(E), tree: Tree, params: []const i64, f: Fn(E) $R) Rows(R) {
            _ = self;
            _ = tree;
            _ = f;
            return .{ .params = params };
        }
    };
}

fn direct(min: i64) Rows(i64) {
    const posts = Src(Post){};
    return posts.where(|p| => p.id > min).select(|p| => p.id); // #error(S031): a query lives in the function that wrote it (its parameters and sources are on this function's stack), so it can't be returned: run it here and return the rows; to share a projection declare a view (query.view), to share a condition write a function
}

fn through_local(min: i64) Rows(i64) {
    const posts = Src(Post){};
    const q = posts.where(|p| => p.id > min).select(|p| => p.id);
    return q.take(3); // #error(S031): a query lives in the function that wrote it (its parameters and sources are on this function's stack), so it can't be returned: run it here and return the rows; to share a projection declare a view (query.view), to share a condition write a function
}

var kept: ?Rows(i64) = null;

fn stored(min: i64) void {
    const posts = Src(Post){};
    kept = posts.where(|p| => p.id > min).select(|p| => p.id); // #error(S031): a query lives in the function that wrote it (its parameters and sources are on this function's stack), so it can't be stored outside it: run it here and return the rows; to share a projection declare a view (query.view), to share a condition write a function
}

fn passed_in(q: Rows(i64)) Rows(i64) { // 借的是调用方的：能返回
    return q.take(1);
}

fn run_here(min: i64) usize { // 当场用掉：返回的是结果
    const posts = Src(Post){};
    const q = posts.where(|p| => p.id > min).select(|p| => p.id);
    return passed_in(q).count();
}

pub fn main() void {
    _ = direct(1).count() + through_local(1).count() + run_here(1);
    stored(1);
}
