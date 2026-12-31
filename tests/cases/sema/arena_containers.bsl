// S106（有 deinit 却没放）：内存全从区里要的不报；拿别的分配器也要过的、里面还有不是内存的照旧报；自己的区用 @arena 标
import std.io;
import std.core.mem;
import std.core.collections.{HashMap, List, RawList};

const Ctx = struct { @arena a: mem.Allocator, heap: mem.Allocator };

@arena
fn scratch(c: *const Ctx) mem.Allocator { return c.a; }

fn in_param(@arena a: mem.Allocator, b: mem.Allocator) usize {
    var xs: RawList(u32) = .{};
    xs.push(a, 1);
    var ys: RawList(u32) = .{}; // #error(S106): 'ys' has a 'deinit' but is never released
    ys.push(b, 1);
    return xs.items.len + ys.items.len;
}

// 自己的类型：deinit 只放内存（收分配器的），或者标了 @arena 的
const Doc = struct {
    rows: RawList(u8) = .{},

    pub fn deinit(self: *Doc, a: mem.Allocator) void { self.rows.deinit(a); }
    pub fn add(self: *Doc, a: mem.Allocator) void { self.rows.push(a, 1); }
};

const Log = struct {
    file: io.File,
    rows: RawList(u8) = .{},

    pub fn init(a: mem.Allocator, file: io.File) Log {
        var out = Log{ .file };
        out.rows.push(a, 1);
        return out;
    }

    @arena
    pub fn deinit(self: *Log) void { _ = self; }
};

const Open = struct {
    n: u32 = 0,

    pub fn init(a: mem.Allocator) Open { _ = a; return .{}; }
    pub fn deinit(self: *Open) void { self.n = 0; } // 关着别的东西：不收分配器，也没标
};

fn fill(a: mem.Allocator, out: *RawList(u32)) void { out.push(a, 1); }

pub fn main() !void {
    const heap = mem.c_allocator();
    var arena = mem.Arena.init(heap);
    defer arena.deinit();
    const a = arena.allocator();

    var xs: RawList(u32) = .{};
    xs.push(a, 1);
    var ys = List(u32).init(a);
    ys.push(2);
    var m: HashMap(u32, u32) = .{};
    m.put(a, 1, 2);
    const text = try mem.try_dupe(a, u8, "x");
    var both: RawList(u32) = .{}; // #error(S106): 'both' has a 'deinit' but is never released
    both.push(a, 1);
    both.push(heap, 2);
    var direct = List(u32).init(arena.allocator());
    direct.push(3);
    var plain = List(u32).init(heap); // #error(S106): 'plain' has a 'deinit' but is never released
    plain.push(4);

    var inside: RawList(u32) = .{}; // 只在 lambda 里拿 a 要内存
    const keep = |x: u32| => inside.push(a, x);
    keep(1);
    var leaky: RawList(u32) = .{}; // #error(S106): 'leaky' has a 'deinit' but is never released
    const spill = |x: u32| => leaky.push(heap, x);
    spill(1);

    var filled: RawList(u32) = .{}; // 交给别的函数往里放
    fill(a, &filled);
    var half: RawList(u32) = .{}; // #error(S106): 'half' has a 'deinit' but is never released
    fill(heap, &half);

    const c = Ctx{ .a, .heap };
    var zs: RawList(u32) = .{};
    zs.push(c.a, 1);
    var ws: RawList(u32) = .{};
    ws.push(scratch(&c), 1);
    var hs: RawList(u32) = .{}; // #error(S106): 'hs' has a 'deinit' but is never released
    hs.push(c.heap, 1);

    var kids: RawList(u32) = .{}; // 带着区的上下文和它一起交出去
    walk(&c, &kids);
    var held = Doc{}; // 经字段往里放的，算在它头上
    held.rows.push(a, 1);
    var mixed = Doc{}; // #error(S106): 'mixed' has a 'deinit' but is never released
    mixed.rows.push(heap, 1);
    io.println($"{kids.items.len} {held.rows.items.len} {mixed.rows.items.len}");

    var doc = Doc{};
    doc.add(a);
    const log = Log.init(a, undefined);
    const open = Open.init(a); // #error(S106): 'open' has a 'deinit' but is never released
    io.println($"{xs.items.len} {ys.items.len} {m.len()} {text.len} {both.items.len} {direct.items.len} {plain.items.len}");
    io.println($"{zs.items.len} {ws.items.len} {hs.items.len} {doc.rows.items.len} {log.rows.items.len} {open.n} {in_param(a, heap) + build(a, heap)}");
}

// 和区的分配器放进同一个结构体：以后照它要内存（写小 make 时撞上，2026-12-30）
const Build = struct { @arena a: mem.Allocator, state: *RawList(u32) };

fn build(@arena a: mem.Allocator, heap: mem.Allocator) usize {
    var state: RawList(u32) = .{};
    const b = Build{ .a, .state = &state };
    b.state.push(b.a, 1);
    var other: RawList(u32) = .{}; // #error(S106): 'other' has a 'deinit' but is never released
    const c = Build{ .a, .state = &other };
    c.state.push(b.a, 1);
    other.push(heap, 1);
    return state.items.len + other.items.len;
}

fn walk(c: *const Ctx, out: *RawList(u32)) void {
    out.push(c.a, 1);
}

const Wrong = struct { @arena n: u32 }; // #error(S025): '@arena' goes on a mem.Allocator whose memory is all released together
