// 类型里套的类型、常量、函数（syntax.md 第 5 节）：字段的类型能直接写后面才声明的里层类型；里层类型的方法里直接写的名字
// 一层层往外找（外层的函数、常量、别的里层类型）；泛型类型的实例也一样；while 的继续表达式看得见捕获；
// 块结尾的语句（for / if）后面另起一行，开头的 in 是新的语句（移植 C++ 的 sum_tree 时补的）
// #output: list 3 2
// #output: walk 1 2 3 total 6
// #output: generic 7 cap 4
// #output: in 3 1
import std.io;
import std.core.mem;
import std.heap;

const Stack = struct {
    top: ?*Cell = null, // Cell 在后面才声明
    size: usize = 0,

    const Cell = struct { value: u32, below: ?*Cell };

    pub fn push(self: *Stack, a: mem.Allocator, v: u32) anyerror!void {
        const c = mem.create(a, Cell) catch |err| return err;
        c.* = .{ .value = v, .below = self.top };
        self.top = c;
        self.size += 1;
    }

    pub fn deinit(self: *Stack, a: mem.Allocator) void {
        var it = self.top;
        while (it) |c| {
            it = c.below;
            mem.destroy(a, c);
        }
    }

    // 从底往上走：里层类型的方法里直接用外层的函数 bottom、常量 limit、里层类型 Cell
    pub const Walker = struct {
        at: usize = 0,
        cells: [limit]?*Cell = .{ null, null, null, null },

        pub fn sum(self: *Walker, s: *const Stack) u32 {
            var n: usize = 0;
            var it = s.top;
            while (it) |c| : (it = c.below) {
                self.cells[n] = c;
                n += 1;
            }
            var total: u32 = 0;
            while (self.at < n) : (self.at += 1) total += value_at(self.cells[n - 1 - self.at]);
            return total;
        }
    };

    const limit: usize = 4;

    fn value_at(c: ?*Cell) u32 {
        return if (c) |x| x.value else 0;
    }

    pub fn bottom(self: *const Stack) u32 {
        var it = self.top;
        var last: u32 = 0;
        while (it) |c| : (it = c.below) last = c.value;
        return last;
    }
};

const Ring(T: type) = struct {
    slots: [capacity]Slot = undefined,
    len: usize = 0,

    const capacity: usize = 4;
    const Slot = struct { value: T, used: bool };

    pub fn put(self: *Ring(T), v: T) void {
        self.slots[self.len % capacity] = .{ .value = v, .used = true };
        self.len += 1;
    }

    pub const Reader = struct {
        pub fn first(r: *const Ring(T)) T {
            return pick(r, 0);
        }
    };

    fn pick(r: *const Ring(T), i: usize) T {
        return r.slots[i].value;
    }
};

// 叫 in 的变量（in 只在 x in xs 里当关键字）：for 块后面另起一行的 in.x 是新的语句，不是 for … in …
const Box = struct { x: [2]u32 = .{ 0, 0 } };

fn fill(b: *Box) u32 {
    const in = b;
    for (0..2) |i| {
        in.x[i] = i as u32 + 1;
    }
    if (in.x[1] > 0) {
        in.x[1] += 0;
    }
    in.x[0] += 2;
    return in.x[0];
}

pub fn main() anyerror!void {
    const a = heap.gpa();
    var s = Stack{};
    const failed_with: ?anyerror = finish: {
        s.push(a, 1) catch |err| break :finish err;
        s.push(a, 2) catch |err| break :finish err;
        s.push(a, 3) catch |err| break :finish err;
        io.println($"list {s.size} {s.top.?.below.?.value}");
        var w = Stack.Walker{};
        io.println($"walk {s.bottom()} 2 3 total {w.sum(&s)}");
        var r = Ring(u32){};
        r.put(7);
        io.println($"generic {Ring(u32).Reader.first(&r)} cap {Ring(u32).capacity}");
        var b = Box{};
        io.println($"in {fill(&b)} {b.x[0] - 2}");
        break :finish null;
    };
    s.deinit(a);
    if (failed_with) |failure| return failure;
}
