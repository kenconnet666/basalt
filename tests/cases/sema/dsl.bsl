// 字符串 DSL 的编译期检查（syntax.md 第 16.1 节）：#compile_error_at 报在调用处的字面量里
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
    exec("select {x} from {y}", .{ .x = 1 as u8 }); // #error(S029): no argument named 'y'
    exec("select {x", .{ .x = 1 as u8 }); // #error(S029): this '{' isn't closed
    exec("ok {x}", .{ .x = 1 as u8 });
}
