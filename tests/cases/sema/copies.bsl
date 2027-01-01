// 改的是一份拷贝：说出它是从哪拷来的、怎么指着原来那一个——照“取它的地址”“声明成 var”改，编得过，原来那个纹丝不动
import std.core.collections.{HashMap, List};
import std.heap;
import std.io;

const Level = struct {
    price: i64, left: u32,

    fn reduce(self: *Level, n: u32) void { self.left -= n; }
};

fn take(l: *Level, n: u32) void { l.left -= n; }

fn by_value(l: Level) void {
    take(l, 1); // #error(S002): 'l' is a parameter, a copy of the caller's: take 'l: *Level' and pass 'l' itself
}

fn read_only(xs: []const Level) void {
    const x = xs[0];
    take(x, 1); // #error(S002): declare 'x' with 'var' and pass its address, '&x'
}

pub fn main() void {
    var xs = List(Level).init(heap.gpa());
    defer xs.deinit();
    xs.push(.{ .price = 1, .left = 5 });
    const best = xs.last().!;
    take(best, 1); // #error(S002): 'best' is a copy: to change the one it came from point at it, 'const best = xs.last_ptr().!;', and pass 'best' itself
    take(&best, 1); // #error(S002): point at it, 'const best = xs.last_ptr().!;'
    best.reduce(1); // #error(S009): 'best' is a copy: to change the one it came from point at it, 'const best = xs.last_ptr().!;'
    best.left = 1; // #error(S009): 'best' is a copy, and declared 'const'
    const first = xs.items[0];
    take(first, 1); // #error(S002): 'const first = &xs.items[0];'
    if (xs.first()) |x| take(x, 1); // #error(S002): capture a pointer, '|*x|'
    for x in xs.items { take(x, 1); } // #error(S002): loop over pointers, 'for *x in …', and pass 'x' itself
    const own = Level{ .price = 2, .left = 2 };
    take(own, 1); // #error(S002): declare 'own' with 'var' and pass its address, '&own'
    var mine = own;
    take(mine, 1); // #error(S002): pass its address: '&mine'
    const other = xs.last() ?? return;
    other.left = 2; // #error(S009): point at it, 'const other = xs.last_ptr() ?? …;'
    const inner = xs.items.last().!;
    take(inner, 1); // #error(S002): 'const inner = &xs.items[^1];'
    var maybe: ?Level = own;
    const held = maybe ?? return;
    take(held, 1); // #error(S002): 'const held = &(maybe ?? …);'
    const right = xs.last_ptr().!; // 照提示写的：都对
    take(right, 1);
    right.reduce(1);
    right.left = 1;

    var m = HashMap(i32, i32){};
    defer m.deinit(heap.gpa());
    _ = m.take(1); // #error(S012): did you mean 'remove'?
    by_value(own);
    read_only(xs.items);
    io.println($"{mine.left}");
}
