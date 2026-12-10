// scope 声明（syntax.md 第 10.1 节）：块结束时倒序调 deinit（带实参的写在 scope(…) 里）；和 defer 排在一个次序里；出错离开时也调
// #output: open a
// #output: open b
// #output: work
// #output: close b
// #output: close a
// #output: open c
// #output: close c (pool 9)
// #output: failed: empty
// #batch: 2
import std.io;

const File = struct {
    name: []const u8,

    pub fn open(name: []const u8) File {
        io.println($"open {name}");
        return .{ .name = name };
    }

    pub fn deinit(self: *File) void {
        io.println($"close {self.name}");
    }
};

const Pooled = struct {
    name: []const u8,

    pub fn deinit(self: *Pooled, pool: u32) void {
        io.println($"close {self.name} (pool {pool})");
    }
};

fn fails() !void {
    return error.empty;
}

fn copy() !void {
    scope a = File.open("a");
    scope b = File.open("b");
    io.println("work");
}

fn pooled() !void {
    scope(9) c: Pooled = .{ .name = "c" };
    io.println("open c");
    try fails();
    io.println("not reached");
}

pub fn main() void {
    copy() catch {};
    pooled() catch |e| {
        if (e == error.empty) io.println("failed: empty");
    };
}
