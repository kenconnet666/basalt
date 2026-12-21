// 编译期用分配器：List / 结构体元素（HashMap 不行：#hash 依赖运行时的种子） / 字符串拼接都能在 comptime 里跑；分配器在编译期只是占位，分配落在求值的格子上
// #output: 3 6 a=1,b=22, 1>2>3 42
import std.io;
import std.core.mem;
import std.core.collections.{List};

const Pair = struct { k: u32, v: u32 };

fn list_len(a: mem.Allocator) usize {
    var xs = List(i32).init(a);
    defer xs.deinit();
    xs.push(1);
    xs.push(2);
    xs.push(3);
    return xs.items.len;
}

fn pair_sum(a: mem.Allocator) u32 {
    var ps = List(Pair).init(a);
    defer ps.deinit();
    for i in [0..12) { ps.push(.{ .k = i as u32, .v = i as u32 + 1 }); } // 超过 8 个：要扩容
    var sum: u32 = 0;
    for p in ps.items { sum += p.v; }
    return sum - 72; // 1 + … + 12 = 78
}

fn text(a: mem.Allocator) []const u8 {
    var out = List(u8).init(a);
    out.append_slice("a=1,");
    out.append_slice("b=22,");
    return out.to_owned_slice();
}

// 链表：编译期用 mem.create 造节点，结果里的 *const Node 变成运行时的常量（每个指针各拷一份）
const Node = struct { v: i32, next: ?*const Node };

fn chain(a: mem.Allocator) Node {
    const c3 = mem.create(a, Node);
    c3.* = .{ .v = 3, .next = null };
    const c2 = mem.create(a, Node);
    c2.* = .{ .v = 2, .next = c3 };
    return .{ .v = 1, .next = c2 };
}

// 接口值在编译期也能调：按槽找到函数
const Doubler = interface {
    fn twice(self: *Self, x: i32) i32;
};

const Calc = struct {
    k: i32,
    pub fn twice(self: *Calc, x: i32) i32 {
        return x * 2 + self.k;
    }
};

fn via_interface() i32 {
    var c = Calc{ .k = 0 };
    const d = &c as Doubler;
    return d.twice(21);
}

const n1: usize = comptime blk(list_len);
const n2: u32 = comptime blk2(pair_sum);
const s1: []const u8 = comptime blk3(text);

fn blk(f: *const fn (mem.Allocator) usize) usize {
    var buf: [1]u8 = undefined;
    var fb = mem.FixedBuffer.init(&buf);
    return f(fb.allocator());
}

fn blk2(f: *const fn (mem.Allocator) u32) u32 {
    var buf: [1]u8 = undefined;
    var fb = mem.FixedBuffer.init(&buf);
    return f(fb.allocator());
}

fn blk3(f: *const fn (mem.Allocator) []const u8) []const u8 {
    var buf: [1]u8 = undefined;
    var fb = mem.FixedBuffer.init(&buf);
    return f(fb.allocator());
}

fn make_chain() Node {
    var buf: [1]u8 = undefined;
    var fb = mem.FixedBuffer.init(&buf);
    return chain(fb.allocator());
}

const head: Node = comptime make_chain();
const twice: i32 = comptime via_interface();

pub fn main() void {
    io.println($"{n1} {n2} {s1} {head.v}>{head.next.!.v}>{head.next.!.next.!.v} {twice}");
}
