// scope 声明（syntax.md 第 10.1 节）：块结束时倒序调 deinit（带实参的写在 scope(…) 里）；和 defer 排在一个次序里；出错离开时也调。
// 交出去（return x、take x）的那条路上不再 deinit；交给的函数返回错误就算没交（try 往上交时照样 deinit、catch 的处理里又回到手里）；
// 只在一部分路上交出去时，没交的路在汇合处释放
// #output: open a
// #output: open b
// #output: work
// #output: close b
// #output: close a
// #output: open c
// #output: close c (pool 9)
// #output: failed: empty
// #output: open d
// #output: kept d
// #output: open e
// #output: pushed e
// #output: open bad
// #output: close bad
// #output: full
// #output: open g
// #output: kept g
// #output: after if
// #output: open g
// #output: close g
// #output: after if
// #output: open bad
// #output: push failed
// #output: close bad
// #output: after catch
// #output: open l0
// #output: close l0
// #output: open l1
// #output: kept l1
// #output: open w
// #output: kept w
// #output: loop done
// #output: open w
// #output: close w
// #output: loop done
// #output: open m
// #output: loaded m
// #output: open m
// #output: close m
// #output: close m
// #output: load failed
// #output: open p
// #output: picked p
// #output: close p
import std.core.io;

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

fn keep(f: File) void {
    io.println($"kept {f.name}");
}

// 失败时东西还在调用方手里
fn push(f: File) !void {
    if (f.name == "bad") return error.full;
    io.println($"pushed {f.name}");
}

fn make(name: []const u8) File {
    scope f = File.open(name);
    return f; // 交出去：这里不 close
}

fn handover() !void {
    scope d = make("d");
    keep(take d);
    scope e = File.open("e");
    try push(take e);
    scope bad = File.open("bad");
    try push(take bad); // push 失败：bad 照样 close，再往上交
    io.println("not reached");
}

fn partial(flag: bool) void {
    scope g = File.open("g");
    if (flag) keep(take g);
    io.println("after if"); // 没交的那条路在 if 汇合处就 close 了
}

fn retry() void {
    scope h = File.open("bad");
    push(take h) catch {
        io.println("push failed");
    };
    io.println("after catch");
}

fn each() void {
    var i: u32 = 0;
    while (i < 2) : (i += 1) {
        scope f = File.open(if (i == 0) "l0" else "l1");
        if (i == 1) keep(take f);
    }
}

fn find(n: u32) void {
    scope f = File.open("w");
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        if (i == 2) {
            keep(take f);
            break;
        }
    }
    io.println("loop done"); // 没 break 出来的那条路：出循环时 close
}

fn load(ok: bool) !File {
    scope m = File.open("m");
    if (!ok) return error.empty;
    return m;
}

fn loads() !void {
    scope m = try load(true); // 交过来的东西接着由这里管
    io.println($"loaded {m.name}");
    _ = try load(false); // 出错往上交：上面的 m 照样 close
}

fn pick() File {
    scope a = File.open("p");
    const r = blk: {
        break :blk take a;
    };
    return r;
}

pub fn main() void {
    copy() catch {};
    pooled() catch |e| {
        if (e == error.empty) io.println("failed: empty");
    };
    handover() catch |e| {
        if (e == error.full) io.println("full");
    };
    partial(true);
    partial(false);
    retry();
    each();
    find(5);
    find(1);
    loads() catch |e| {
        if (e == error.empty) io.println("load failed");
    };
    scope p = pick();
    io.println($"picked {p.name}");
}
