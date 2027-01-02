// 大的结构体从可空、错误联合、迭代器里取出来：release 档直接指着刚算出来的那份，不多拷一遍；看得见的行为和拷一份的一样（2027-01-01）
// #release
// #output: 7 7 100
// #output: 1 9
// #output: 5 105 5
// #output: 0 1 2 3 | 6
// #output: no: bad
// #output: 3 8 3
import std.io;

const Big = struct {
    a: [40]u32,
    fn make(n: u32) Big { var b: Big = undefined; for *x, i in b.a, [0 as u32 ..) { x.* = n + i * 0; } return b; }
};

var kept: ?Big = null;

@inline(.never) fn maybe(n: u32) ?Big { return if (n == 0) null else Big.make(n); }
@inline(.never) fn risky(n: u32) !Big { return if (n == 0) error.bad else Big.make(n); }
@inline(.never) fn first(b: *const Big) u32 { return b.a[0]; }
@inline(.never) fn change() void { kept = Big.make(100); }

const Count = struct {
    n: u32 = 0,
    pub fn next(self: *Count) ?Big { if (self.n == 4) return null; defer self.n += 1; return Big.make(self.n); }
};

pub fn main() void {
    kept = Big.make(7);
    if (kept) |k| { // 从变量里取的是一份拷贝：变量后来改了它不变
        const before = first(&k);
        change();
        io.println($"{before} {first(&k)} {first(&kept.!)}");
    }
    const one = maybe(1) ?? return;
    const nine = maybe(9) ?? one;
    io.println($"{first(&one)} {first(&nine)}");
    var mine = risky(5) catch return; // 能改的也是自己的一份
    const was = mine;
    mine.a[0] += 100;
    io.println($"{first(&was)} {first(&mine)} {mine.a[1]}");
    var sum: u32 = 0;
    var last: ?*const Big = null;
    for b in Count{} { io.print($"{first(&b)} "); sum += b.a[39]; last = &b; _ = last; }
    io.println($"| {sum}");
    if (risky(0)) |b| io.println($"{first(&b)}") else |e| io.println($"no: {e}");
    var i: u32 = 3;
    while (maybe(i)) |b| : (i += 5) { // 每一轮是新的一份
        const c = maybe(i + 0) ?? return;
        if (i > 8) break;
        io.print($"{first(&b)} ");
        if (i == 8) { io.println($"{first(&c) - 5}"); break; }
    }
}
