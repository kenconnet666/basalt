// 编译期解析字符串 DSL（syntax.md 第 16.1 节）：comptime 的字符串参数，每个不同的字面量一个实例（C 名字带 _s1）；
// 解析的函数在编译期跑，结果（带切片的结构体）是常量；inline for 按占位符展开，#has_field / #field 按名字取实参
// #output: update acct set bal = bal - ? where id = ? <- 5, 7
// #output: select ? <- 1
// #output: plain text <-
// #batch: 4
import std.io;

const Param = struct { name: []const u8, offset: u32 };

const Plan = struct {
    text: []const u8,
    params: []const Param,
    bad_at: u32, // 没写完的 { 在哪（没有是 max）
};

const none: u32 = 0xffffffff;

// "a {x} b" → 文本 "a ? b"，占位符 x
fn parse(s: []const u8) Plan {
    var text: [256]u8 = undefined;
    var ps: [16]Param = undefined;
    var n: usize = 0;
    var len: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] != '{') {
            text[len] = s[i];
            len += 1;
            continue;
        }
        var j = i + 1;
        while (j < s.len and s[j] != '}') j += 1;
        if (j == s.len) return .{ .text = "", .params = ps[0..0], .bad_at = i as u32 };
        ps[n] = .{ .name = s[i + 1 .. j], .offset = i as u32 };
        n += 1;
        text[len] = '?';
        len += 1;
        i = j;
    }
    return .{ .text = text[0..len], .params = ps[0..n], .bad_at = none };
}

fn exec(comptime sql: []const u8, args: $A) void {
    const plan = comptime parse(sql);
    if (plan.bad_at != none) #compile_error_at(sql, plan.bad_at, "this '{' isn't closed");
    inline for (plan.params) |p| {
        if (!#has_field(A, p.name)) #compile_error_at(sql, p.offset, $"no argument named '{p.name}'");
    }
    io.print($"{plan.text} <-");
    inline for (plan.params, 0..) |p, i| {
        io.print($"{if (i == 0) " " else ", "}{#field(args, p.name)}");
    }
    io.println("");
}

pub fn main() void {
    exec("update acct set bal = bal - {n} where id = {id}", .{ .n = 5 as i64, .id = 7 as u32 });
    exec("select {x}", .{ .x = 1 as u8 });
    exec("plain text", .{});
}
