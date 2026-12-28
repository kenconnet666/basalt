// 新手常见的几处：遍历表写两个名字、按名字找枚举成员、is not 带名字、忽略错误、整个结构体当切片给
import std.io;
import std.heap;
import std.core.mem;
import std.core.collections.{HashMap, List};

const Op = enum { push, add };

const Token = union(enum) { str: []const u8, num: i64, eof };

const Args = struct { list: [][]const u8, bytes: []u8 };

fn step() !i32 { return 1; }

fn count(xs: []const []const u8) usize { return xs.len; }

fn tables(m: *HashMap(u32, List(u8))) void {
    for _, *list in m { list.deinit(); } // #error(S010): a map gives one item holding both: 'for .{ .value = *list } in m'
    for id, _ in m { io.println($"{id}"); } // #error(S010): 'for .{ .key = id } in m'
}

fn text(t: Token) ![]const u8 {
    if (t is not .str name) return error.not_text; // #error(P001): 'is not' has nothing to give a name to
    return "";
}

fn sum(xs: []const Token) i64 {
    var n: i64 = 0;
    for x in xs {
        if (x is not .num v or v < 0) { continue; } // #error(P001): take the value out, and leave when it's something else
        n += 1;
    }
    return n;
}

fn up() !void {
    step(); // #error(S002): the error of this call is ignored: hand it on with 'try' in front, or handle it with 'catch'
    _ = step(); // #error(S002): cannot discard !i32 with '_ =': hand it on with 'try' in front
}

pub fn main() !void {
    var m = HashMap(u32, List(u8)){};
    defer m.deinit(heap.gpa());
    tables(&m);
    const op = Op.parse("push") ?? return error.unknown_op; // #error(S012): 'fmt.parse_enum(Op, "push")' finds the member with this name
    io.println($"{op}");
    const args = Args{ .list = &.{}, .bytes = &.{} };
    io.println($"{count(args)}"); // #error(S002): (its field 'list' is one: 'args.list')
    const e = m.get_or_put(heap.gpa(), 3, .init(heap.gpa()));
    if (!e.found_existing) io.println("new"); // #error(S012): gives a pointer to the value itself
    try up();
    _ = try text(.eof);
    _ = sum(&.{});
}

const User = struct { id: u32, name: []const u8 };

fn finding(us: []const User) void {
    io.println($"{us.index_of(|u| => u.id == 5) ?? 0}"); // #error(S002): 'index_of' looks for one value; the ones that fit a test: 'us.index_where(|u| => u.id == 5)'
    if (us.contains(|u| => u.id == 5)) io.println("in"); // #error(S002): 'seq.items(us).any(|u| => u.id == 5)'
    io.println($"{us.position(|u| => u.id == 5) ?? 0}"); // #error(S012): did you mean 'index_where'?
    io.println($"{us.index_where(|u| => u.id == 5) ?? 0}");
}

import std.thread.sync.{Mutex, CondVar}; // #error(S012): 'Condition' (import std.thread.sync.{Condition})

const Counter = struct {
    lock: Mutex = .{},
    hits: Atomic(u32) = .init(0), // #error(S001): it's in the module 'std.core.atomic', add 'import std.core.atomic.{Atomic};'
    total: AtomicU64, // #error(S001): it's 'Atomic(T)' (import std.core.atomic.{Atomic})
};
