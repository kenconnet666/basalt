// 编译期就知道条件的 if / switch 走到的那支走不下去时，同一块里后面的语句在这个实例里不查（syntax.md 第 7、9 节，同 Zig）：
// 不报 S104（别的实例、平台上走得到），只在后面用到的参数不算没用过；普通的 return 后面照样报 S104、照样查
import builtin;

const P = struct { x: u32 };

fn width(T: type, scale: usize) usize {
    if (#type_kind(T) != .int and #type_kind(T) != .float) return 1;
    return #lanes(T) * scale;
}

fn per_os(on_windows: u32, elsewhere: u32) u32 {
    switch (builtin.os) {
        .windows => return on_windows,
        else => return elsewhere,
    }
}

// 编译期的 switch 走到的分支 return 了：后面的也不查
fn os_name(fallback: []const u8) []const u8 {
    switch (builtin.os) {
        .windows => return "windows",
        .linux => return "linux",
        else => {},
    }
    return fallback;
}

// 运行时的条件：后面的照查
fn runtime(n: u32) u32 {
    if (n > 3) return 1;
    return #lanes(P); // #error(S002): #lanes takes an integer or float
}

// 普通的 return 后面：走不到（S104），照样查
fn plain() usize {
    return 1;
    const x: usize = 2; // #error(S104): never reached
    return x + #lanes(P); // #error(S002): #lanes takes an integer or float
}

// 走到的那支没 return：后面照查
fn falls_through(T: type, n: usize) usize {
    if (#type_kind(T) == .struct_) {
        _ = n;
    }
    return #lanes(T) + n; // #error(S002): #lanes takes an integer or float
}

pub fn main() void {
    _ = width(u8, 2);
    _ = width(P, 2);
    _ = per_os(1, 2);
    _ = os_name("other");
    _ = runtime(1);
    _ = plain();
    _ = falls_through(P, 1);
}
