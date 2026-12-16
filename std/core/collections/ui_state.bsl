//*
界面的状态和记忆化 std.core.ui_state（docs/std.md 第 5 节；第十六批，用户 2026-12-12 定做成库、不加语法：#src() 当默认参数拿调用处
当键，id(a, i, || => { … }) 压 id 栈，同 egui；样子自己定的）。立即模式的界面每帧把画的代码重新跑一遍，控件的状态（展开没有、滚到哪、
输入框里的字）和算过的东西（排版、测量）按“调用处 + 压着的 id”存在这里；这一帧没用到的在 end 时放掉（不再画的控件的状态跟着没了）。

    var ui = ui_state.Store{};
    // 用完后调用 ui.deinit(a)，提前返回也要释放。
    // 每帧：
    ui.begin();
    const open = ui.state(a, bool, false) catch |err| return err;          // 键是写它的这一行（加上压着的 id），指针跨帧不变
    for (items, 0..) |it, i| {
        ui.push_id(a, i) catch |err| return err;
        const current = ui.state(a, bool, false);
        ui.pop_id();
        const sel = current catch |err| return err;
    }
    ui.id(a, item.name, || => { … }) catch |err| return err;
    const lay = ui.memo(a, .{ text, width }, || => measure(text, width)) catch |err| return err;
    ui.end(a);

同一行写了两次、又没压 id 的，拿到的是同一份（同 egui 要 push_id 的情形）；同一个键换了类型时放掉旧的、按新的类型重建。
memo 的结果按值存：自己占着内存的（分配来的切片）不替它放，那种用 state 自己管。只给一个线程用。
*//

import builtin;
import std.core.mem;
import std.core.collections.{HashMap, List};

// 一份状态：p 指着 Cell(T)，free 按 T 放掉它
const Slot = struct {
    p: *anyopaque,
    free: *fn (*anyopaque, mem.Allocator) void,
    type_name: []const u8, // 同一个键换了类型时认得出
    frame: u64, // 最后一次用到是哪一帧
};

fn Cell(T: type) type {
    return struct {
        value: T,
        deps: u64 = 0, // memo 的依赖的哈希
        valid: bool = false, // memo 算过没有

        fn destroy(p: *anyopaque, a: mem.Allocator) void {
            mem.destroy(a, p as *Self);
        }
    };
}

pub const Store = struct {
    slots: HashMap(u64, Slot) = .{},
    ids: List(u64) = .{}, // id 栈：压的是和下面一层混好的哈希
    frame: u64 = 0,

    pub fn deinit(self: *Store, a: mem.Allocator) void {
        var it = self.slots.iter();
        while (it.next()) |e| e.value.free(e.value.p, a);
        self.slots.deinit(a);
        self.ids.deinit(a);
        self.* = .{};
    }

    // 一帧开始：帧号加一，id 栈应该是空的（上一帧压了没弹是用错了）
    pub fn begin(self: *Store) void {
        if (self.ids.items.len != 0) #panic("ui_state: push_id without pop_id in the last frame");
        self.frame += 1;
    }

    // 一帧结束：这一帧没用到的放掉
    pub fn end(self: *Store, a: mem.Allocator) void {
        var stale: List(u64) = .{};
        var it = self.slots.iter();
        while (it.next()) |e| {
            if (e.value.frame != self.frame) stale.push(a, e.key) catch { stale.deinit(a); return; }; // 内存不够就留到下一帧再放
        }
        for (stale.items) |k| {
            const s = self.slots.remove(k).?;
            s.free(s.p, a);
        }
        stale.deinit(a);
    }

    // 有几份状态（测试、调试用）
    pub fn len(self: *const Store) usize {
        return self.slots.len();
    }

    pub fn push_id(self: *Store, a: mem.Allocator, key: $K) mem.Error!void {
        self.ids.push(a, #hash(.{ self.top(), #hash(key) })) catch |err| return err;
    }

    pub fn pop_id(self: *Store) void {
        _ = self.ids.pop() orelse #panic("ui_state: pop_id without push_id");
    }

    // 块里压着 key：ui.id(a, i, || => { … })
    pub fn id(self: *Store, a: mem.Allocator, key: $K, body: Fn() void) mem.Error!void {
        self.push_id(a, key) catch |err| return err;
        body();
        self.pop_id();
    }

    // 调用处的状态：第一次是 init，之后是上一帧留下的；指针在这份状态放掉以前一直有效
    pub fn state(self: *Store, a: mem.Allocator, T: type, init: T, at: builtin.Src = #src()) mem.Error!*T {
        const c = self.cell(a, T, init, at) catch |err| return err;
        return &c.value;
    }

    // 调用处记住的结果：deps 的 #hash 和上一次一样就直接给，不一样（或者第一次）才调 f
    pub fn memo(self: *Store, a: mem.Allocator, deps: $D, f: Fn() $R, at: builtin.Src = #src()) mem.Error!R {
        const h = #hash(deps);
        const c = self.cell(a, R, undefined, at) catch |err| return err;
        if (!c.valid or c.deps != h) {
            c.value = f();
            c.deps = h;
            c.valid = true;
        }
        return c.value;
    }

    fn top(self: *const Store) u64 {
        return if (self.ids.items.len == 0) 0 else self.ids.items[^1];
    }

    fn cell(self: *Store, a: mem.Allocator, T: type, init: T, at: builtin.Src) mem.Error!*Cell(T) {
        const k = #hash(.{ self.top(), at.file, at.line, at.func });
        const tn = #type_name(T);
        if (self.slots.get_ptr(k)) |s| {
            if (s.type_name == tn) {
                s.frame = self.frame;
                return s.p as *Cell(T);
            }
            s.free(s.p, a); // 同一个键换了类型：放掉旧的
            _ = self.slots.remove(k);
        }
        const c = mem.create(a, Cell(T)) catch |err| return err;
        c.* = .{ .value = init };
        const outcome: mem.Error!*Cell(T) = finish: {
            self.slots.put(a, k, .{ .p = c, .free = Cell(T).destroy, .type_name = tn, .frame = self.frame }) catch |err| break :finish err;
            break :finish c;
        };
        if (outcome) |_| {} else |_| { mem.destroy(a, c); }
        return outcome;
    }
};

import std.core.testing;

fn checkbox(ui: *Store, a: mem.Allocator, click: bool) anyerror!bool {
    const on = ui.state(a, bool, false) catch |err| return err;
    if (click) on.* = !on.*;
    return on.*;
}

// 循环里的一行：压着 i，里面的 state 是同一个调用处
fn row(ui: *Store, a: mem.Allocator, i: usize) anyerror!u32 {
    ui.push_id(a, i) catch |err| return err;
    const outcome: anyerror!u32 = finish: {
        const n = ui.state(a, u32, 10) catch |err| break :finish err;
        n.* += i as u32;
        break :finish n.*;
    };
    ui.pop_id();
    return outcome;
}

test "ui_state：状态按调用处跨帧留着，循环里压 id 分开，没画的放掉" {
    const a = testing.allocator();
    var ui = Store{};
    const failed_with: ?anyerror = finish: {
        ui.begin();
        #expect(checkbox(&ui, a, true) catch |err| break :finish err) catch |err| break :finish err; // checkbox 里那一行是键：同一个调用处
        for (0..3) |i| _ = row(&ui, a, i) catch |err| break :finish err; // 10、11、12
        ui.end(a);
        #expect(ui.len() == 4) catch |err| break :finish err;
        ui.begin();
        #expect(!(checkbox(&ui, a, true) catch |err| break :finish err)) catch |err| break :finish err; // 上一帧是 true，点一下变 false
        var sum: u32 = 0;
        for (0..2) |i| sum += (row(&ui, a, i) catch |err| break :finish err); // 只画了前两个（10、12）：第三个在 end 时放掉
        ui.end(a);
        #expect(sum == 22 and ui.len() == 3) catch |err| break :finish err;
        break :finish null;
    };
    ui.deinit(a);
    if (failed_with) |failure| return failure;
}

var measured: u32 = 0;

fn measure(text: []const u8, width: u32) u32 {
    measured += 1;
    return text.len as u32 * width;
}

test "ui_state：memo 依赖不变不重算，变了重算；id 的块写法" {
    const a = testing.allocator();
    var ui = Store{};
    const failed_with: ?anyerror = finish: {
        var width: u32 = 2;
        for (0..3) |frame| {
            if (frame == 2) width = 3;
            ui.begin();
            ui.id(a, "row", || => {
                const v = ui.memo(a, .{ "abc", width }, || => measure("abc", width)) catch 0;
                #expect(v == 3 * width) catch {};
            }) catch |err| break :finish err;
            ui.end(a);
        }
        #expect(measured == 2) catch |err| break :finish err;
        break :finish null;
    };
    ui.deinit(a);
    if (failed_with) |failure| return failure;
}
