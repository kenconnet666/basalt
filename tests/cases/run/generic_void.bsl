// #output: 3 2 true true
// 泛型里的 !T 正好是 !void：|v| 照样能写，v 是个 void，能返回、能存（重试一件不给值的事）
import std.io;

fn retry(n: usize, f: Fn() !$T) !T {
    var last: anyerror = error.never_ran;
    for _ in [0..n) {
        if (f()) |v| return v else |e| last = e;
    }
    return last;
}

fn keep(f: Fn() !$T) !T {
    const v = try f();
    return v;
}

fn Box(T: type) type {
    return struct {
        value: T = undefined,
        ok: bool = false,

        fn fill(self: *Self, f: Fn() !T) void {
            if (f()) |v| {
                self.value = v;
                self.ok = true;
            } else |_| {}
        }
    };
}

pub fn main() !void {
    var tries: u32 = 0;
    const n = try retry(3, || => {
        tries += 1;
        if (tries < 3) return error.busy;
        return tries;
    });
    var again: u32 = 0;
    try retry(3, || => {
        again += 1;
        if (again < 2) return error.busy;
    });
    try keep(|| => { if (again == 9) return error.never; });
    var b = Box(void){};
    b.fill(|| => { if (again == 9) return error.never; });
    var c = Box(u32){};
    c.fill(|| => if (again == 9) error.never else 7);
    io.println($"{n} {again} {b.ok} {c.value == 7}");
}
