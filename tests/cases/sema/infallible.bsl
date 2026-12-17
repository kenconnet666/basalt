// S117：返回 !T 却推不出任何错误（只分配，分配失败直接停）就不用 !；该报的和不该报的
import builtin;
import std.core.mem;
import std.core.fmt;

fn label(a: mem.Allocator, n: u32) ![]u8 { // #error(S117): 'label' can't return an error
    return fmt.alloc_print(a, $"#{n}");
}

fn twice(a: mem.Allocator) ![]u8 { // #error(S117): 'twice' can't return an error
    const s = try label(a, 2);
    return s;
}

// 真会出错的：不报
fn parse(s: []const u8) !u32 {
    if (s.len == 0) return error.empty;
    return 1;
}

// 经函数指针调的：推不出，不报
fn call(f: *fn () !u32) !u32 {
    return f();
}

fn seven() !u32 { // 当值用了（交给 call）：签名要对得上，不报
    return 7;
}

// 有 errdefer 的：不报
fn guarded(a: mem.Allocator) ![]u8 {
    const s = mem.alloc(a, u8, 4);
    errdefer mem.free(a, s);
    return s;
}

// 出错的那支只在别的目标上编（编译期就知道这里走不到、没查）：别的目标上会出错，不报
fn elsewhere(s: []const u8) !u32 {
    if (builtin.os == .none) return parse(s);
    return 0;
}

pub fn main() !void {
    const a = mem.c_allocator();
    mem.free(a, try twice(a));
    _ = try parse("1");
    _ = try call(seven);
    mem.free(a, try guarded(a));
    _ = try elsewhere("2");
}
