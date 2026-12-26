// if (可能出错的值) |*x|：指着里面的那份，能改；算出来的先放进临时的，指针只读、只看不拷（同可选的 |*v|）；出错时走 else
// #output: 5 6
// #output: made 3 6
// #output: bad
// #output: 12
import std.io;

const Box = struct {
    n: i32,

    fn twice(self: *const Box) i32 {
        return self.n * 2;
    }
};

fn open(n: i32) !Box {
    if (n < 0) return error.bad;
    return .{ .n };
}

fn grow(r: *!i32) void {
    if (r.*) |*x| x.* += 2 else |_| {}
}

pub fn main() void {
    var r: !Box = open(5);
    if (r) |*x| {
        io.print($"{x.n}");
        x.n += 1;
    } else |_| {}
    io.println($" {if (r) |x| x.n else |_| 0}"); // 改的是原来的那份
    for n in [_]i32{ 3, -1 } {
        if (open(n)) |*x| {
            io.println($"made {x.n} {x.twice()}");
        } else |e| {
            io.println($"{#error_name(e)}");
        }
    }
    var k: !i32 = 10;
    grow(&k);
    io.println($"{k catch 0}");
}
