// 没人实例化的泛型：跟类型参数无关的错照样报（selfhost/front/sema/guesses.bsl），跟它有关的、拿不准的不报，用它的时候才知道
import std.io;
import std.core.math;

fn lost(x: $T) T {
    const s: []const u8 = 5; // #error(S002): expected []const u8, found integer literal
    nowhere(x); // #error(S001): unknown function 'nowhere'
    s = ""; // #error(S009): const
    return x;
}

pub fn Shelf(T: type) type {
    return struct {
        items: []const T,

        pub fn first(self: *const Shelf(T)) ?T {
            const n: u32 = "x"; // #error(S002): expected u32, found []const u8
            io.printx("a"); // #error(S012): module 'io' has no 'printx'
            if (n == self.items.leng) return null; // #error(S012): has no field 'leng'
            return self.items[0];
        }

        pub fn count(self: *const Shelf(T), more: usize) usize {
            const total = self.items.len + more;
            const total = 3; // #error(S003): shadows another local
            return total;
        }
    };
}

// 要看 T 是什么：一条都不报
fn duck(x: $T, comptime n: usize) usize {
    const Wide = #Int(.unsigned, #bits(T) * 2); // 结构体样子的 T 没有 #bits
    const w: Wide = x as Wide;
    const four: [4]u8 = [_]u8{0} ** n; // n 是猜的
    const p = &x;
    if (x.ready() or p.done) return x.len + four.len;
    var out: T = x;
    out.count += 1;
    return #size_of(T) + w as usize;
}

// 重载的运算符收 T 的那一份，字面量落在 T 上：T 是什么才知道收不收得下（2027-01-01）
fn halves(x: math.Complex($T)) math.Complex(T) { return 2 * x * 0.5 + 1; }

fn by_kind(x: $T) u32 {
    if (#type_kind(T) == .int) return x as u32;
    const text: []const u8 = x.name; // 别的样子的 T
    return text.len as u32;
}

// 有人用的照旧：只报用到的那个实例里的
fn used(x: $T) T {
    return x;
}

pub fn main() void {
    _ = used(1 as u32);
}
