// 编译期算出来是错误：#compile_error 的话里带得上是哪个错误，报在用的人那里
fn parse(text: []const u8) !u32 {
    if (text.len == 0) return error.empty_text;
    return text.len as u32;
}

fn size(comptime text: []const u8) u32 {
    return comptime parse(text) catch |e| #compile_error($"size(\"{text}\"): {e}"); // #error(S029): size(""): error.empty_text
}

pub fn main() void {
    _ = size("abc");
    _ = size("");
}
