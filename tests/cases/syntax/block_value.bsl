// 块的最后一行不是它的值（Rust、Kotlin 是）：只报一句、说怎么写；漏了分号的调用照旧
import std.io;

fn parse(s: []const u8) !i32 { return if (s.len == 0) error.empty else 3; }

pub fn main() void {
    const n = parse("x") catch |e| {
        io.println($"{e}");
        0 // #error(P001): a block has no value of its own (its last line isn't its result)
    };
    const m = if (n > 2) {
        io.println("big");
        n * 2 // #error(P001): in a function or a lambda write 'return', anywhere else set a 'var' before the block and assign it here
    } else 5;
    io.println($"{n} {m}");
    if (n > 3) {
        io.println("last") // #error(P001): expected ';' at the end of this line
    }
}
