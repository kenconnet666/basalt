// power assert（syntax.md 的测试一节）：#expect 失败时，条件里能打出来的子表达式按算的先后打出值（值只算一次）；
// and 的右边只在左边成立时才算，不提前存
// #test
// #exit: 1
// #output:   price = 12.5
// #output:   qty = 3
// #output:   qty as f64 = 3
// #output: #expect(total == price * (qty as f64)) failed: left 36, right 37.5 (==)
// #output:   twice(a + 1) - 3 < a = false
// #output:   s = "hello"
// #output: 0 passed, 3 failed
import std.core.str;

fn twice(x: i32) i32 {
    return x * 2;
}

test "两边和里面的值" {
    const price: f64 = 12.5;
    const qty: i32 = 3;
    const total: f64 = 36;
    #expect(total == price * (qty as f64)) catch |err| return err;
}

test "and 的左边" {
    const a: i32 = 4;
    const name: []const u8 = "abc";
    #expect(twice(a + 1) - 3 < a and name.len == 3) catch |err| return err;
}

test "不是比较" {
    const s: []const u8 = "hello";
    #expect(str.starts_with(s, "xy")) catch |err| return err;
}
