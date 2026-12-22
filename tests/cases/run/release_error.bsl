// release 档 main 返回错误时也打出错误一路往上交的位置（syntax.md 第 10.2 节）
// #release
// #exit: 1
// #output: error.empty_input
// #output: release_error.bsl:11  parse
// #output: release_error.bsl:15  load
// #output: release_error.bsl:20  pass
// #output: release_error.bsl:25  main
fn parse(text: []const u8) !i32 {
    if (text.len != 0) return text[0] as i32;
    return error.empty_input;
}

fn load(text: []const u8) !i32 {
    return try parse(text) + 1;
}

// 直接转交结果的一层也在
fn pass(text: []const u8) !i32 {
    return load(text);
}

pub fn main() !void {
    const none: []const u8 = #black_box("" as []const u8);
    _ = try pass(none);
}
