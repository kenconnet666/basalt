// comptime var、comptime { … } 的编译期检查（syntax.md 第 16 节）
const Small = struct { a: u8 };

comptime {
    if (#size_of(Small) != 2) #compile_error("Small must be 2 bytes"); // #error(S029): Small must be 2 bytes
}

fn runtime_changes(xs: []const u32) void {
    comptime var n: usize = 0;
    for (xs) |x| {
        n += 1; // #error(S028): 'n' is a comptime var
    }
    if (xs.len > 2) n = 5; // #error(S028): 'n' is a comptime var
}

fn reads_runtime(k: u32) void {
    comptime var v: u32 = 0;
    comptime {
        v = k; // #error(S028): 'k' is only known at run time
    }
    comptime {
        return; // #error(S013): can't leave a 'comptime { … }' block
    }
}

fn untyped() void {
    comptime var z = 0; // #error(S006): no type to land on
}

pub fn main() void {
    runtime_changes(&.{ 1, 2 });
    reads_runtime(1);
    untyped();
}
