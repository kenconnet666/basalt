// release 档的调用栈和 debug 档一样每层都有名字和行号：小函数都内联进了 main，靠调试信息里的内联记录展开（build.md 第 4.2 节）
// #release
// #not: wasm32（wasm 上没有调用栈、栈的保护页）
// #exit: 101
// #output: panic: no price for mug
// #output: at tests/cases/run/release_trace.bsl:15
// #output: #0 release_trace.price_of  tests/cases/run/release_trace.bsl:15
// #output: #1 release_trace.total  tests/cases/run/release_trace.bsl:21
// #output: #2 release_trace.main  tests/cases/run/release_trace.bsl:26
// #output: #3 main
const Item = struct { name: []const u8, price: i32 };

fn price_of(item: *const Item) i32 {
    if (item.price > 0) return item.price;
    #panic("no price for mug");
}

fn total(items: []const Item) i32 {
    var sum: i32 = 0;
    for *item in items {
        sum += price_of(item);
    }
    return sum;
}

pub fn main() void { _ = total(&.{ .{ .name = "tea", .price = 3 }, .{ .name = "mug", .price = 0 } }); }
