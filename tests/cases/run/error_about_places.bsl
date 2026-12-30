// #release
// #output: 1 [refused by the door]
// #output: 2 [in an errdefer]
// #output: 3 [inner]
// #output: 4 []
// #output: 5 [new one]
// #output: 6 [added on the way]
// #output: 7 []
// 给错误附的说明写在哪都行：return error.x 前面、errdefer 里、catch 里补一句；里层说过的说了算；处理掉的不串到下一个
import std.diag;
import std.io;

fn before() !void {
    diag.error_about("refused by the door");
    return error.refused;
}

fn late() !void {
    errdefer diag.error_about("in an errdefer");
    return error.refused;
}

fn inner() !void {
    errdefer diag.error_about("inner");
    return error.refused;
}

fn outer() !void {
    inner() catch |e| {
        diag.error_about("outer");
        return e;
    };
}

fn plain() !void { return error.plain; }

// 上一个错误处理掉了，再出一个新的
fn after() !void {
    inner() catch {};
    diag.error_about("new one");
    return error.other;
}

fn adds() !void {
    plain() catch |e| {
        diag.error_about("added on the way");
        return e;
    };
}

fn show(n: u32, r: !void) void {
    var buf: [200]u8 = undefined;
    if (r) io.println("fine") else |_| io.println($"{n} [{diag.error_said(&buf)}]");
}

pub fn main() void {
    show(1, before());
    show(2, late());
    show(3, outer());
    show(4, plain());
    show(5, after());
    show(6, adds());
    show(7, plain());
}
