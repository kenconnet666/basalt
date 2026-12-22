// --checks：release 档也查下标、溢出（build.md 第 4.2 节），报在那一行
// #checks
// #not: wasm32（wasm 上没有调用栈、栈的保护页）
// #exit: 101
// #output: panic: index 7 is out of bounds for length 3
// #output: at tests/cases/run/release_checks.bsl:8
fn pick(items: []const i32, at: usize) i32 {
    return items[at];
}

pub fn main() void { _ = #black_box(pick(&.{ 1, 2, 3 }, #black_box(7 as usize))); }
