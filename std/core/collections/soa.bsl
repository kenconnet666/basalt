//*
按字段分开放的列表（SoA，struct of arrays；std.md 第 1、5 节，第十五批）：每个字段一列连着放，按字段遍历时只读用得到的列
（循环能向量化、缓存不浪费在别的字段上），同 Zig 的 MultiArrayList、Jai 的 SOA。全 0 就是空的；要分配的方法收分配器；只给一个线程用。

    var ps: SoA(Particle) = .{};
    // 用完后调用 ps.deinit(a)，提前返回也要释放。
    try ps.push(a, .{ .x = 1, .y = 2, .vx = 0.5, .vy = 0 });
    const xs = ps.items("x");                    // []f32：x 这一列（增删以后要重新拿：可能搬了家）
    for (xs, ps.items("vx")) |*x, v| x.* += v;   // 只碰两列
    const p = ps.get(0);                         // 拼回一个 Particle
*//

import std.core.mem;

// 每个字段一列：[]字段的类型（长度是容量；空的是 &.{}，切片不能是全 0）
pub fn Columns(T: type) type {
    comptime var fs: [#fields(T).len]#StructField = undefined;
    for (#fields(T), 0..) |f, i| fs[i] = .{ .name = f.name, .type = []f.type, .default = &.{} };
    return #Struct(&fs);
}

// 名字是 name 的那一列的切片类型
pub fn Column(T: type, comptime name: []const u8) type {
    for (#fields(T)) |f| {
        if (f.name == name) return []f.type;
    }
    #compile_error("SoA: the struct has no field with this name");
}

pub const SoA(T: type) = struct {
    cols: Columns(T) = .{},
    len: usize = 0, // 装了几个
    cap: usize = 0, // 每一列的长度

    pub fn deinit(self: *Self, a: mem.Allocator) void {
        for (#fields(T)) |f| mem.free(a, #field(self.cols, f.name));
        self.* = .{};
    }

    // name 这一列里装着的那些（增删以后要重新拿）
    pub fn items(self: *const Self, comptime name: []const u8) Column(T, name) {
        return #field(self.cols, name)[0..self.len];
    }

    // 第 i 个拼回一个 T
    pub fn get(self: *const Self, i: usize) T {
        var out: T = undefined;
        for (#fields(T)) |f| #field(out, f.name) = #field(self.cols, f.name)[0..self.len][i];
        return out;
    }

    pub fn set(self: *Self, i: usize, v: T) void {
        for (#fields(T)) |f| #field(self.cols, f.name)[0..self.len][i] = #field(v, f.name);
    }

    pub fn push(self: *Self, a: mem.Allocator, v: T) mem.Error!void {
        if (self.len == self.cap) (self.grow(a, if (self.cap == 0) 8 else self.cap * 2) catch |err| return err);
        self.len += 1;
        self.set(self.len - 1, v);
    }

    pub fn pop(self: *Self) ?T {
        if (self.len == 0) return null;
        const v = self.get(self.len - 1);
        self.len -= 1;
        return v;
    }

    // 拿走第 i 个，最后一个挪过来补上（不保持先后，O(1)）
    pub fn swap_remove(self: *Self, i: usize) T {
        const v = self.get(i);
        self.set(i, self.get(self.len - 1));
        self.len -= 1;
        return v;
    }

    pub fn clear(self: *Self) void {
        self.len = 0;
    }

    // 每一列换成 cap 长的：新的都要到了才换（中途要不到时原来的照旧能用）
    fn grow(self: *Self, a: mem.Allocator, cap: usize) mem.Error!void {
        var fresh: Columns(T) = .{};
        var got: usize = 0;
        const rollback: Fn() void = || => {
            var k: usize = 0;
            for (#fields(T)) |f| {
                if (k < got) mem.free(a, #field(fresh, f.name));
                k += 1;
            }
        };
        for (#fields(T)) |f| {
            #field(fresh, f.name) = mem.alloc(a, f.type, cap) catch |err| { rollback(); return err; };
            got += 1;
        }
        for (#fields(T)) |f| {
            const old = #field(self.cols, f.name);
            for (0..self.len) |i| #field(fresh, f.name)[i] = old[i];
            mem.free(a, old);
        }
        self.cols = fresh;
        self.cap = cap;
    }
};

// ---------------------------------------------------------------- 测试

import std.core.testing;

const Particle = struct { x: f32, y: f32, vx: f32, alive: bool };

test "SoA：按列放、按列改、拼回来、拿走" {
    const a = testing.allocator();
    var ps: SoA(Particle) = .{};
    const failed_with: ?anyerror = finish: {
        for (0..20) |i| (ps.push(a, .{ .x = i as f32, .y = 0, .vx = 0.5, .alive = i % 2 == 0 }) catch |err| break :finish err);
        #expect(ps.len == 20 and ps.cap >= 20) catch |err| break :finish err;
        for (ps.items("x"), ps.items("vx")) |*x, v| x.* += v; // 只碰 x、vx 两列
        const p = ps.get(3);
        #expect(p.x == 3.5 and p.vx == 0.5 and !p.alive) catch |err| break :finish err;
        ps.set(0, .{ .x = -1, .y = 9, .vx = 0, .alive = false });
        #expect(ps.items("y")[0] == 9) catch |err| break :finish err;
        const gone = ps.swap_remove(0); // 最后一个（19）挪到 0
        #expect(gone.x == -1 and ps.len == 19 and ps.items("x")[0] == 19.5) catch |err| break :finish err;
        const last = ps.pop().?;
        #expect(last.x == 18.5 and ps.len == 18) catch |err| break :finish err;
        var alive: usize = 0;
        for (ps.items("alive")) |b| {
            if (b) alive += 1;
        }
        #expect(alive == 8) catch |err| break :finish err; // 偶数的活着：10 个，set(0) 改掉一个、pop 拿走 18
        ps.clear();
        #expect(ps.pop() == null) catch |err| break :finish err;
        break :finish null;
    };
    ps.deinit(a);
    if (failed_with) |failure| return failure;
}
