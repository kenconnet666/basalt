// 装不进内存的数组、栈上放不下的局部变量
import std.core.mem;

const T = struct { a: [4611686018427387904]u64 }; // #error(S007): an array of 4611686018427387904 u64 is larger than any memory
const Page = struct { bytes: [2 << 20]u8, used: usize };

fn use(a: mem.Allocator) void {
    var xs: [100_000_000]u64 = undefined; // #error(S122): 'xs' puts 762.9 MB on the stack, and a stack holds a few MB at most: allocate it ('mem.alloc(a, u64, 100000000)'), or make it a 'var' of the module
    var page: Page = undefined; // #error(S122): 'page' puts 2.0 MB on the stack
    @allow(.big_local)
    var on_purpose: [2 << 20]u8 = undefined;
    var fine: [64 << 10]u8 = undefined;
    xs[0] = 1;
    page.used = 0;
    on_purpose[0] = 0;
    fine[0] = 0;
    _ = xs[1] + page.used + on_purpose[1] + fine[1];
    const ys = mem.alloc(a, u64, 100_000_000);
    defer mem.free(a, ys);
}

var kept: [2 << 20]u8 = undefined; // 模块级的不在栈上

pub fn main() void {
    use(mem.c_allocator());
    kept[0] = 1;
    const t: T = undefined;
    _ = t;
}

// #not: 32bit（那么大的长度先就放不进 usize；放在最后：上面的行号不变）
