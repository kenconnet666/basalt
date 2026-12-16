// 常量数组由模块保存。空切片可以作为可写列表的初值，非空可写切片仍要有独立存储。
import std.io;
import std.core.collections.{List};
import std.core.mem;

const Pair = struct { label: []const u8, values: [2]u32 };
const Item = union(enum) { value: u64, label: []const u8, empty };

@inline(.never)
fn words() []const u32 {
    return &.{ 1, 0x01020304, 0xffffffff };
}

@inline(.never)
fn choose(empty: bool) []const u32 {
    if (empty) return &.{};
    return words();
}

@inline(.never)
fn rows() []const Pair {
    return &.{
        .{ .label = "A\x00B", .values = .{ 1, 2 } },
        .{ .label = "雪", .values = .{ 3, 4 } },
    };
}

@inline(.never)
fn items() []const Item {
    return &.{ Item{ .value = 0x123456789abcdef0 }, Item{ .label = "ab" }, Item.empty };
}

@inline(.never)
fn empty_list() List(u32) {
    return .{};
}

@inline(.never)
fn write_word(xs: []u32, x: u32) u32 {
    xs[1] = x;
    return xs[0] + xs[1];
}

@inline(.never)
fn writable(x: u32) u32 {
    return write_word(&.{ 4, 5 }, x);
}

// 以 void 关闭可选的调试字段。求值仍须按声明顺序完成。
const Marker = struct { left: u32, owner: void, right: u32 };
var visits: u32 = 0;

@inline(.never)
fn visit(n: u32) void {
    visits = visits * 10 + n;
}

@inline(.never)
fn markers(n: u32) Marker {
    return .{ .left = n, .owner = visit(1), .right = n + 1 };
}

@inline(.never)
fn empty_fields() Marker {
    return .{ .left = 10, .owner = #zero(void), .right = 20 };
}

@inline(.never)
fn owner_slot(p: *Marker) *void {
    return &p.owner;
}

@inline(.never)
fn readonly_slot(p: *const Marker) *const void {
    return &p.owner;
}

pub fn main() void {
    var pair = markers(13);
    const addr = #int_from_ptr(&pair) + #offset_of(Marker, "owner");
    if (#int_from_ptr(owner_slot(&pair)) != addr or #int_from_ptr(readonly_slot(&pair)) != addr) #panic("owner slot");
    const fixed = empty_fields();
    if (visits != 1 or pair.left != 13 or pair.right != 14 or fixed.left != 10 or fixed.right != 20) #panic("unit");
    const a = words();
    const b = choose(false);
    const records = rows();
    const values = items();
    if (choose(true).len != 0 or a.len != 3 or b.ptr != a.ptr) #panic("lifetime");
    if (a[1] != 0x01020304 or b[2] != 0xffffffff) #panic("words");
    if (records.len != 2 or records[0].label != "A\x00B" or records[1].label != "雪" or records[1].values[0] != 3) #panic("rows");
    if (values.len != 3 or values[0].value != 0x123456789abcdef0 or values[1].label != "ab" or values[2] != .empty) #panic("union");
    if (writable(7) != 11 or writable(0) != 4) #panic("writable");
    const alloc = mem.c_allocator();
    var list = empty_list();
    if (list.items.len != 0 or list.cap != 0) #panic("initial list");
    list.push(alloc, 42) catch #panic("allocation");
    const result = list.items[0];
    list.deinit(alloc);
    if (result != 42) #panic("list");
    io.println("static slices ok");
}
