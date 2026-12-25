// if / while 的条件里 and 串着的 x is T 名字：名字在它后面的条件和 then 里都看得见；条件以外的 and 串里，它后面的几段看得见
// #output: tall box, other, big circle, other; looked 7
// #output: 4 -1 -1 -1
// #output: 10 0 3 0
// #output: 6 3 0
// #output: comptime true
// #output: true false true false; true; looked 10; true
import std.io;

const Shape = union(enum) { circle: f32, box: struct { w: i32, h: i32 }, none };
const Leaf = struct { n: i32 };
const Tree = Leaf | []const u8;

var looked: i32 = 0;

fn pick(i: i32) Shape {
    looked += 1;
    return if (i == 0) .{ .circle = 2.5 } else if (i == 1) .{ .box = .{ .w = 3, .h = 4 } } else .none;
}

fn kind(i: i32, on: bool) []const u8 {
    if (on and pick(i) is .box b and b.w < b.h) return "tall box";
    if (pick(i) is .circle r and r > 2.0) return "big circle" else if (i > 5 and pick(i) is .box _) return "no";
    return "other";
}

fn two(a: ?i32, b: ?i32) i32 {
    return if (a is i32 x and b is i32 y and x < y) y - x else -1;
}

fn mixed(t: Tree, s: Shape) i32 {
    if (t is Leaf l and s is .box b) {
        return l.n + b.w;
    } else if (t is []const u8 text and text.len > 2 and text[0] == 'a') {
        return text.len as i32;
    }
    return 0;
}

const Stack = struct {
    items: [4]Shape,
    n: usize = 4,

    fn top(self: *Stack) ?Shape {
        if (self.n == 0) return null;
        self.n -= 1;
        return self.items[self.n];
    }
};

pub fn main() void {
    io.println($"{kind(1, true)}, {kind(1, false)}, {kind(0, true)}, {kind(9, true)}; looked {looked}");
    io.println($"{two(1, 5)} {two(5, 1)} {two(null, 1)} {two(1, null)}");
    io.println($"{mixed(Leaf{ .n = 7 }, pick(1))} {mixed(Leaf{ .n = 7 }, .none)} {mixed("abc", .none)} {mixed("bcd", .none)}");
    var s = Stack{ .items = .{ .none, .{ .circle = 1 }, .{ .circle = 2 }, .{ .circle = 3 } } };
    var sum: f32 = 0;
    var turns: i32 = 0;
    while (turns < 10 and s.top() is Shape x and x is .circle r) : (turns += 1) sum += r;
    io.println($"{sum} {turns} {s.n}");
    // comptime 管到比较为止，and 另一边是运行时的
    const live = turns > 2;
    if (comptime #size_of(u32) * 2 == 8 and live) io.println($"comptime {1 + comptime #size_of(u32) * 2 > 8}");
    const box = Shape{ .box = .{ .w = 3, .h = 4 } };
    const tall = box is .box b and b.w < b.h; // 不在条件里：整串算完名字就没了
    const flat = box is .box b and b.w > b.h;
    const either = !(box is .circle r and r > 1) and (box is .none or box is .box q and q.h == 4);
    looked = 9;
    const lazy = flat and pick(0) is .circle r and r > 1; // 前一段不成立，pick 不跑
    const run = pick(0) is .circle r and r == 2.5;
    io.println($"{tall} {flat} {either} {lazy}; {run}; looked {looked}; {comptime wide(3)}");
}

fn wide(n: i32) bool {
    const s: Shape = .{ .box = .{ .w = n, .h = 1 } };
    return s is .box b and b.w > b.h;
}
