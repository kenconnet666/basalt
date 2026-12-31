// 文件、路径、C 回调：别的语言的习惯写法说清这里怎么写
import std.io;
import std.heap;
import std.core.mem;

fn files(a: mem.Allocator, dir: []const u8) !void {
    const names = try io.fs.open_dir(dir); // #error(S012): it's a method of Io: 'io.blocking().read_dir(a, path)'
    const info = try io.fs.stat(dir); // #error(S012): it's a method of Io: 'io.blocking().stat(path)'
    const one = io.path.join(a, &.{ dir, "x" }); // #error(S010): 'join' takes the parts one by one, two to four of them, 'join_all' a list of any length: 'io.path.join(a, dir, "x")'
    const three = io.path.join(a, dir, "x", "y", "z", "w.txt"); // #error(S010): 'io.path.join_all(a, &.{ dir, "x", "y", "z", "w.txt" })'
    _ = .{ names, info, one, three };
}

fn by_size(p: *const anyopaque, q: *const anyopaque) callconv(.C) i32 { // #error(P001): leave the calling convention out
    _ = .{ p, q };
    return 0;
}

const Compare = *fn(*const anyopaque, *const anyopaque) callconv(.C) i32; // #error(P001): leave the calling convention out

pub fn main() !void {
    try files(heap.gpa(), ".");
    const f: Compare = by_size;
    _ = f;
    io.println("=" * 20); // #error(S002): printing it n times needs no memory
}

const Kind = enum { player, goblin };

const Unit = struct {
    kind: Kind,
    hp: i32,

    fn alive(self: *const Unit) bool { return self.hp > 0; }
};

fn units(us: *List(Unit)) void {
    us.remove_if(|u| => !u.alive()); // #error(S012): 'retain' keeps the ones that fit, so the test turns round: 'retain(|u| => u.alive())'
    us.removeIf(|u| => u.hp < 3); // #error(S012): 'retain(|u| => !(u.hp < 3))'
    const k = us.items[0].kind;
    io.println(k.to_string()); // #error(S012): its name is '#tag_name(k)'
    io.println($"{us.front().hp}"); // #error(S012): where the first one is 'xs[0]'
    const one = Unit.new(.goblin, 3); // #error(S012): it's made of its fields, 'Unit{ .kind = …, .hp = … }'
    us.extend(.{ us.items[0], us.items[1] }); // #error(S012): several go on the end with 'append_slice(&.{ us.items[0], us.items[1] })'
    _ = one;
    _ = us.items[0] + us.items[1]; // #error(S012): write it inside, 'fn operator+(a: Unit, b: Unit) Unit { … }'
    for u in us.items: io.println($"{u.hp}"); // #error(P001): the body of a 'for' is in braces
    thread.sleep(100ms); // #error(L003): a length of time is made with '.from_ms(100)'
}

import std.thread;
import std.core.collections.{List};
