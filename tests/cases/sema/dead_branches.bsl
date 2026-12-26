// 编译期就知道不走的那支：体照样不查（类型、成员随平台、随 T 变），只有不认识的名字报——换个平台、换个 T 才编到，照样是错
import builtin;
import std.io;

const Os = enum { windows, linux, macos, other };
const os: Os = switch (builtin.os) { .windows => .windows, .linux => .linux, .macos => .macos, else => .other };

fn here() []const u8 {
    if (builtin.os == .wasi) {
        const name = lookup("HOME"); // #error(S001): unknown function 'lookup'
        return name;
    }
    if (os == .other and builtin.os == .none) return missing; // #error(S001): unknown name 'missing'
    return "here";
}

// 走不到的那支里类型对不上、没有的成员：不报
fn size_of_kind(x: $T) usize {
    if (#type_kind(T) == .slice) return x.len;
    if (#type_kind(T) == .struct_) return x.count;
    const Wide = if (#type_kind(T) == .int) #Int(.unsigned, #bits(T) * 2) else T;
    return #size_of(Wide);
}

// 走不到的分支里推不出的局部类型：名字照样认
fn elements(x: $T) usize {
    if (#type_kind(T) == .slice) {
        const E = #elem(T);
        if (#type_kind(E) == .optional) {
            const Inner = #elem(E);
            const one: ?Inner = null;
            return if (one == null) #size_of(Inner) else 0;
        }
        return x.len * #size_of(E);
    }
    return 0;
}

pub fn main() void {
    io.println($"{here()} {size_of_kind("abc")} {size_of_kind(3 as u16)} {elements("abc")} {elements(1 as u8)}");
}
