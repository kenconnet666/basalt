// !noreturn：只会失败的函数（同 Zig）——try 以后走不到，能放在要值的地方；return 它在哪个 !T 的函数里都行
// #release
// #output: 12
// #output: bad_digit at 1
// #output: bad_digit at 1
// #output: too_long at 9
// #output: -1 bad_digit
// #output: overflow
// #output: 3 true 2
import std.io;

const Parser = struct {
    text: []const u8,
    at: usize = 0,
    bad: usize = 0, // 错在第几个字

    fn fail(self: *Parser, e: anyerror) !noreturn {
        errdefer self.bad = self.at;
        self.at = 0;
        return e;
    }

    fn digit(self: *Parser) !u32 {
        const c = self.text[self.at];
        const v = if (c >= '0' and c <= '9') c - '0' else try self.refuse();
        self.at += 1;
        return v;
    }

    fn refuse(self: *Parser) !noreturn {
        errdefer self.bad = self.at;
        return error.bad_digit;
    }

    fn number(self: *Parser) !u32 {
        if (self.text.len > 8) {
            self.at = 9;
            return self.long();
        }
        var n: u32 = 0;
        while (self.at < self.text.len) n = n * 10 + try self.digit();
        return n;
    }

    fn long(self: *Parser) !noreturn {
        errdefer self.bad = self.at;
        return error.too_long;
    }

    fn check(self: *Parser) !void { return self.refuse(); }
};

fn kind(n: u32) ![]const u8 {
    switch (n) {
        0 => return "none",
        1 => return "one",
        else => try over(),
    }
}

// 右边走掉的运算：没有结果，后面的不生成
fn left(x: u32) u32 { return x + return 3; }
fn same(x: u32) bool { return x == return true; }
fn either(x: ?u32) u32 { return #max(1, x ?? return 2) * return 5; }

fn over() !noreturn { return error.overflow; }

pub fn main() !void {
    for t in .{ "12", "1x", "123456789" } {
        var p = Parser{ .text = t };
        if (p.number()) |n| io.println($"{n}") else |e| {
            if (e == error.bad_digit) p.check() catch |again| io.println($"{again} at {p.bad}");
            io.println($"{e} at {p.bad}");
        }
    }
    var p = Parser{ .text = "" };
    const v: i32 = p.refuse() catch -1;
    p.refuse() catch |e| { io.println($"{v} {e}"); };
    _ = kind(7) catch |e| { io.println($"{e}"); };
    io.println($"{left(1)} {same(1)} {either(null)}");
}
