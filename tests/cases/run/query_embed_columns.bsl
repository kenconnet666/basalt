// SQL 数据源上的值对象（字段带着叫 Embed 的属性，basalt-query 的 @Embed）：整个实体的 select 把值对象拆成各列，
// 值对象里的值对象接着拆；投影里经过可空的值对象取字段（v.old.city、v.old.geo.lat）照 v.old?.city 推类型——库里那几列都是 NULL 时是 null。
// 数据源在这里是个桩：只看 select 拆成了几列、结果的类型是什么
// #output: whole=11 fields=id,at.city,at.geo.lat,at.geo.lng,at.alt.lat,at.alt.lng,old.city,old.geo.lat,old.geo.lng,old.alt.lat,old.alt.lng
// #output: picked=4 city=?[]const u8 lat=?f64 deep=?f64 plain=f64
import std.io;
import std.core.mem;
import std.core.collections.{List};

const Kind = enum { var_, field, int, float_lit, text, boolean, null_, param, bin, not, is_null, is_not_null, contains, starts_with, ends_with, exists, count, native };
const Op = enum { eq, ne, lt, le, gt, ge, and_, or_, add, sub, mul, div };
const Node = struct { kind: Kind, a: u32 = 0, b: u32 = 0, n: i64 = 0, f: f64 = 0, s: []const u8 = "", op: Op = .eq, args: []const u32 = &.{} };
const OrderTerm = struct { node: u32, desc: bool = false };
const Tree = struct { nodes: []const Node, joins: []const u32, wheres: []const u32, orders: []const OrderTerm, select: []const u32 };

const Embed = struct { prefix: ?[]const u8 = null };

const Geo = struct { lat: f64, lng: ?f64 };
const Place = struct { city: []const u8, @Embed geo: Geo, @Embed alt: ?Geo };
const Venue = struct { id: i64, @Embed at: Place, @Embed old: ?Place };

fn Stub(E: type) type {
    return struct {
        pub const Entity = E;
        pub fn param(self: Stub(E), v: $T) i64 {
            _ = self;
            return v as i64;
        }
        pub fn run_query(self: Stub(E), tree: Tree, params: []const i64, f: Fn(E) $R) Report(R) {
            _ = self;
            _ = f;
            _ = params;
            return .{ .tree = tree };
        }
    };
}

fn Report(R: type) type {
    return struct {
        tree: Tree,
        pub const Row = R;
    };
}

// 节点 i 的字段链：v.at.geo.lat 写成 at.geo.lat
fn path(a: mem.Allocator, t: Tree, i: u32) []const u8 {
    const n = t.nodes[i];
    if (n.kind != .field) return "";
    const base = path(a, t, n.a);
    if (base.len == 0) return n.s;
    var out = List(u8).init(a);
    out.append_slice(base);
    out.push('.');
    out.append_slice(n.s);
    return out.to_owned_slice();
}

pub fn main() void {
    const a = mem.c_allocator();
    const venues = Stub(Venue){};
    const whole = venues.select(|v| => .{ .row = v }); // 单独 select v 不列列（就是整行）；放进对象里才一列列拆
    io.print($"whole={whole.tree.select.len} fields=");
    for s, i in whole.tree.select, [0..) {
        if (i != 0) io.print(",");
        io.print(path(a, whole.tree, s));
    }
    io.println("");
    const picked = venues.select(|v| => .{ .city = v.old.city, .lat = v.old.geo.lat, .deep = v.at.alt.lat, .plain = v.at.geo.lat });
    io.print($"picked={picked.tree.select.len}");
    show_row(picked);
    io.println("");
}

// 结果行的每个字段和它的类型
fn show_row(q: $Q) void {
    _ = q;
    for f in #fields(Q.Row) { io.print($" {f.name}={#type_name(f.type)}"); }
}
