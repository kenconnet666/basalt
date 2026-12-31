// 存进容器的地址活不过容器（S130，selfhost/front/sema/dangling.bsl）
import std.core.collections.{HashMap, List, RawList};
import std.core.mem;
import std.heap;

const Row = []const i32;
const Column = struct { name: []const u8, value: Fn(Row) i32 };

fn total(cs: []const Column) usize { return cs.len; }

// 循环里：lambda 记着这一轮的变量
fn columns(a: mem.Allocator, names: []const []const u8) usize {
    var out = List(Column).init(a);
    defer out.deinit();
    for name, i in names, [0..) {
        out.push(.{ .name, .value = |r| => r[i] }); // #error(S130): 'push' stores a lambda whose context is on this block's stack, and 'out' is read after that block has ended: store it with the values in it, '#fn_box(a, [i] |…| => …)'
    }
    return total(out.items);
}

fn boxed(a: mem.Allocator, names: []const []const u8) usize { // 装了箱的没事
    var out = List(Column).init(a);
    defer out.deinit();
    for name, i in names, [0..) { out.push(.{ .name, .value = #fn_box(a, [i] |r| => r[i]) }); }
    return total(out.items);
}

// 每一项都是同一块缓冲
fn words(a: mem.Allocator, text: []const u8) usize {
    var seen = HashMap([]const u8, u32){};
    defer seen.deinit(a);
    for w in text.split(" ") {
        var buf: [32]u8 = undefined;
        for c, i in w[0..#min(w.len, 32)], [0..) { buf[i] = c | 0x20; }
        seen.get_or_put(a, buf[0..#min(w.len, 32)], 0).* += 1; // #error(S130): 'get_or_put' stores an address into 'buf', and 'seen' is read after that block has ended: store a copy, 'mem.dupe(a, u8, …)'
    }
    return if (seen.contains("the")) 1 else 0;
}

// 返回出去
fn both(@arena a: mem.Allocator, x: i32) []*const i32 {
    var out = List(*const i32).init(a);
    out.push(&x); // #error(S130): 'push' stores an address into 'x', a parameter, and 'out' is returned from this function
    return out.items;
}

const Tokens = struct {
    names: RawList([]const u8) = .{},
    stack: RawList(*const i32) = .{},

    // 存到调用方那边
    fn add(self: *Tokens, a: mem.Allocator, c: u8) void {
        var one = [2]u8{ c, c };
        self.names.push(a, one[0..]); // #error(S130): 'push' stores an address into 'one', and what it's stored in outlives this function: store a copy, 'mem.dupe(a, u8, …)'
    }

    // 压栈、弹栈；defer 弹的；当场清掉的：都不报
    fn deeper(self: *Tokens, a: mem.Allocator, n: i32) i32 {
        const here = n + 1;
        self.stack.push(a, &here);
        const got = if (n < 3) self.deeper(a, here) else self.stack.items.len as i32;
        _ = self.stack.pop();
        return got;
    }

    fn guarded(self: *Tokens, a: mem.Allocator, n: i32) i32 {
        self.stack.push(a, &n);
        defer _ = self.stack.pop();
        return if (n < 3) self.guarded(a, n + 1) else 0;
    }
};

const Line = struct { cells: []const i32 = &.{}, under: []const Line = &.{} };
const Table = struct { rows: []const Line = &.{} };
const Page = struct {
    a: mem.Allocator, last: Table = .{},

    // 抄的只是外面一层
    fn table(self: *Page, n: i32) usize {
        const under = [_]Line{ .{ .cells = &.{} } };
        const cells = [_]i32{ n, n + 1 };
        const rows = [_]Line{ .{ .under = &under }, .{ .cells = &cells } };
        self.last = .{ .rows = mem.dupe(self.a, Line, &rows) }; // #error(S130): the copy still holds an address into 'under', and it's made for this function's caller
        return show(.{ .rows = mem.dupe(self.a, Line, &.{ .{ .cells = &.{ n, 1 } } }) }); // #error(S130): the copy still holds a temporary
    }

    fn whole(self: *Page, n: i32) usize { // 里面的也抄了；照着写死的
        const cells = [_]i32{ n, n + 1 };
        const rows = [_]Line{ .{ .cells = mem.dupe(self.a, i32, &cells) }, .{ .cells = &.{ 1, 2 } } };
        return show(.{ .rows = mem.dupe(self.a, Line, &rows) });
    }

    fn inside(self: *Page, n: i32) usize { // 自己用完就放掉
        const cells = [_]i32{ n, n + 1 };
        const rows = [_]Line{ .{ .cells = &cells } };
        const own = mem.dupe(self.a, Line, &rows);
        defer mem.free(self.a, own);
        return show(.{ .rows = own });
    }
};

fn show(t: Table) usize { return t.rows.len; }

fn sorted(a: mem.Allocator, n: i32) []Line {
    const cells = [_]i32{ n, n + 1 };
    const rows = [_]Line{ .{ .cells = &cells } };
    const own = mem.dupe(a, Line, &rows); // #error(S130): the copy still holds an address into 'cells', and 'own' is returned from this function
    return own;
}

// 经局部的指针、切片写进堆上的，再返回
fn by_alloc(a: mem.Allocator, n: i32) []Line {
    const cells = [_]i32{ n, n + 1 };
    const rows = mem.alloc(a, Line, 2);
    rows[0] = .{ .cells = &cells }; // #error(S130): 'rows[0]' stores an address into 'cells', and 'rows' is returned from this function
    rows[1] = .{ .cells = &cells };
    rows[1] = .{}; // 又写了别的
    return rows;
}

fn by_create(a: mem.Allocator, n: i32) *Table {
    const rows = [_]Line{ .{ .under = &.{} }, .{ .cells = mem.dupe(a, i32, &.{n}) } };
    const p = mem.create(a, Table);
    p.rows = &rows; // #error(S130): 'p.rows' stores an address into 'rows', and 'p' is returned from this function
    return p;
}

fn by_new(a: mem.Allocator, n: i32) *Line {
    const cells = [_]i32{ n, n + 1 };
    return mem.new(a, Line{ .cells = &cells }); // #error(S130): 'mem.new' copies the value, not what it points at
}

fn by_append(a: mem.Allocator, n: i32) []Line {
    const cells = [_]i32{ n, n + 1 };
    const lines = [_]Line{ .{ .cells = &cells } };
    var out = List(Line).init(a);
    out.append_slice(&lines); // #error(S130): the copy still holds an address into 'cells', and 'out' is returned from this function
    return out.to_owned_slice();
}

const Turns = struct {
    waiting: List(*i32),

    fn each(self: *Turns, a: mem.Allocator) i32 { // 自己存进去、自己取空
        var mine: i32 = 1;
        self.waiting.push(&mine);
        const batch = self.waiting.to_owned_slice();
        defer mem.free(a, batch);
        for x in batch { x.* += 1; }
        return mine;
    }
};

fn used_here(a: mem.Allocator, n: i32) i32 { // 在这个函数里用完
    const cells = [_]i32{ n, n + 1 };
    const p = mem.create(a, Line);
    defer mem.destroy(a, p);
    p.* = .{ .cells = &cells };
    return p.cells[0];
}

fn drained(a: mem.Allocator, xs: []const i32) usize {
    var work = List(*const i32).init(a);
    defer work.deinit();
    for x in xs {
        work.push(&x);
        while (work.pop()) |_| {}
    }
    for x in xs { work.push(&x); }
    work.clear();
    return work.items.len;
}

fn heap_made(a: mem.Allocator, xs: []const i32) []*i32 { // 堆上造的
    var out = List(*i32).init(a);
    for x in xs {
        const p = mem.create(a, i32);
        p.* = x;
        out.push(p);
    }
    return out.to_owned_slice();
}

pub fn main() void {
    const a = heap.gpa();
    var t = Tokens{};
    t.add(a, 'c');
    _ = columns(a, &.{"a"}) + boxed(a, &.{"a"}) + words(a, "the the") + both(a, 3).len + drained(a, &.{1}) + heap_made(a, &.{1}).len;
    var p = Page{ .a };
    _ = p.table(1) + p.whole(1) + p.inside(1) + sorted(a, 1).len;
    _ = .{ by_alloc(a, 1), by_create(a, 1), by_new(a, 1), by_append(a, 1), used_here(a, 1), Turns.each };
    _ = t.deeper(a, 0) + t.guarded(a, 0);
}
