// for 接迭代器（syntax.md 第 14、19.1 节）：有 next() ?T 的值、容器的 iter()（集合、双端队列、位集）；
// 变量里的迭代器经地址走（循环完了接着用）；临时的迭代器归这个循环，有 deinit 的在循环结束时调（break / return 出去也调）
// #output: countdown 4 3 2 1 0 | after 0
// #output: deque 10 20 30 | bits 1 5 9
// #output: early 1 2 3 deinit 1 | returned 4 deinit 2
import std.io;
import std.core.mem;
import std.core.collections;

const Countdown = struct {
    n: u32,

    pub fn next(self: *Countdown) ?u32 {
        if (self.n == 0) return null;
        self.n -= 1;
        return self.n;
    }
};

var deinits: u32 = 0;

// 没完没了的：只能 break 出去；归循环的话结束时 deinit
const Naturals = struct {
    i: u32 = 0,

    pub fn next(self: *Naturals) ?u32 {
        self.i += 1;
        return self.i;
    }

    pub fn deinit(self: *Naturals) void {
        _ = self;
        deinits += 1;
    }
};

fn naturals() Naturals {
    return .{};
}

fn first_over(limit: u32) u32 {
    for x in naturals() {
        if (x > limit) return x;
    }
    return 0;
}

pub fn main() anyerror!void {
    var c = Countdown{ .n = 5 };
    io.print("countdown");
    for x in c { io.print($" {x}"); }
    io.println($" | after {c.n}");

    const a = mem.c_allocator();
    var dq = collections.Deque(u32){};
    dq.push_back(a, 20) catch |err| { dq.deinit(a); return err; };
    dq.push_back(a, 30) catch |err| { dq.deinit(a); return err; };
    dq.push_front(a, 10) catch |err| { dq.deinit(a); return err; };
    var bits = collections.BitSet.init(a, 16) catch |err| { dq.deinit(a); return err; };
    bits.set(1);
    bits.set(9);
    bits.set(5);
    io.print("deque");
    for x in dq { io.print($" {x}"); }
    io.print(" | bits");
    for i in bits { io.print($" {i}"); }
    io.println("");

    io.print("early");
    for x in naturals() {
        if (x > 3) break;
        io.print($" {x}");
    }
    io.print($" deinit {deinits}");
    io.println($" | returned {first_over(3)} deinit {deinits}");
    bits.deinit(a);
    dq.deinit(a);
}
