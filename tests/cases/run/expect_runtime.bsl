// 断言也能在普通函数里使用。保留两边的原值、失败编号、浮点精度和字符串窗口。
// #release
// #output: failed: left -9223372036854775808, right 0 (==)
// #output: failed: left 18446744073709551615, right 0 (==)
// #output: failed: left 0.10000000000000001, right -0 (==)
// #output: failed: left 4.9406564584124654e-324, right 1.7976931348623157e+308 (==)
// #output: failed: left true, right false (==)
// #output: failed: left error.missing, right error.busy (==)
// #output: failed: got no error, want error.missing
// #output: failed: got error.busy, want error.missing
// #output: failed: left "\r\n\t\x00\x7f\"\\", right "ok" (==)
// #output: (lengths 200 and 200, first difference at byte 80)
const E = error{ missing, busy };

fn result(fail: bool) E!u32 {
    if (fail) return error.busy;
    return 1;
}

fn failed(r: error{expect_failed}!void) void {
    if (r) |_| {
        #panic("missing assertion failure");
    } else |e| {
        if (e != error.expect_failed) #panic("wrong error code");
    }
}

pub fn main() anyerror!void {
    #expect(true) catch |err| return err;
    const min: i64 = -9223372036854775808;
    const max: u64 = 0xffffffffffffffff;
    failed(#expect(min == 0));
    failed(#expect(max == 0));
    const decimal: f64 = 0.1;
    const minus_zero = #bit_cast(f64, 0x8000000000000000 as u64);
    failed(#expect(decimal == minus_zero));
    const tiny = #bit_cast(f64, 1 as u64);
    const huge = #bit_cast(f64, 0x7fefffffffffffff as u64);
    failed(#expect(tiny == huge));
    const yes = true;
    failed(#expect(yes == false));
    const missing: E = error.missing;
    failed(#expect(missing == error.busy));
    failed(#expect_error(error.missing, result(false)));
    failed(#expect_error(error.missing, result(true)));
    const special: []const u8 = "\r\n\t\x00\x7f\"\\";
    failed(#expect(special == "ok"));
    var a = #zero([200]u8);
    const b = a;
    a[80] = 'x';
    failed(#expect(a[0..] == b[0..]));
}
