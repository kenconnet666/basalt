// 可选（syntax.md 第 9 节）：?T、null、orelse（含 orelse return / continue）、if 和 while 的捕获、.?、== null、可以为空的指针、?*T 比地址；
// ?E 上直接写 .red（落到 E 再包成可选）；catch / orelse 后面走不到末尾的块（{ …; return; }、{ …; break; }、{ …; continue; }）；[]u8 orelse / catch "字面量" 合成 []const u8
// #output: find 7 = 2
// #output: find 9 = none
// #output: k = 0
// #output: sum = 10
// #output: first even = 4
// #output: ptr = 42 null
// #output: same true false true false true
// #output: color green none
// #output: parsed 12 fallback
// #output: until bad 3, digits 12+7=19
// #output: widen hi unknown failed
// #output: ro hi
// #output: picked red green
// #output: caught 42 null 7 9
// #release
import std.io;

fn find(xs: []const i32, want: i32) ?usize {
    for (xs, 0..) |x, i| {
        if (x == want) return i;
    }
    return null;
}

const Counter = struct {
    n: u32,
    limit: u32,

    pub fn next(self: *Counter) ?u32 {
        if (self.n >= self.limit) return null;
        self.n += 1;
        return self.n;
    }
};

fn first_even(xs: []const i32) i32 {
    for (xs) |x| {
        const half = if (x % 2 == 0) x else continue;
        return half;
    }
    return -1;
}

fn index_or_zero(xs: []const i32, want: i32) usize {
    const at = find(xs, want) orelse return 0;
    return at;
}

fn show(p: ?*i32) void {
    if (p) |v| {
        io.print($"{v.*}");
    } else {
        io.print("null");
    }
}

pub fn main() void {
    const xs: [4]i32 = .{ 3, 5, 7, 4 };
    io.print("find 7 = ");
    if (find(&xs, 7)) |at| io.print($"{at}") else io.print("none");
    io.println("");
    io.print("find 9 = ");
    const nine = find(&xs, 9);
    if (nine == null) io.println("none");
    const k = find(&xs, 9) orelse 0;
    io.println($"k = {k}");
    var c = Counter{ .n = 0, .limit = 4 };
    var total: u32 = 0;
    while (c.next()) |v| total += v;
    io.println($"sum = {total}");
    io.println($"first even = {first_even(&xs)}");
    _ = index_or_zero(&xs, 1);
    var answer: i32 = 42;
    io.print("ptr = ");
    show(&answer);
    io.print(" ");
    show(null);
    io.println("");
    const some: ?u32 = 5;
    if (some.? != 5) io.println("wrong");
    var other: i32 = 1;
    const pa: ?*i32 = &answer;
    const none: ?*i32 = null;
    const ca: *const i32 = &answer;
    io.println($"same {pa == &answer} {pa == &other} {pa != none} {none == pa} {ca == &answer}"); // ?*T 和 *T、?*T、*const T 和 *T 比地址
    const col = color_of("g") orelse .red;
    io.println($"color {#tag_name(col)} {if (color_of("x") == null) "none" else "some"}");
    io.println($"parsed {parse_or_log("12")} {if (parse_or_log("zz") == 0) "fallback" else "?"}");
    io.println($"until bad {count_until_bad(&.{ "1", "22", "3", "x", "5" })}, digits {sum_digits(&.{ "12", "no", "7" })}");
    // ?[]u8 orelse "字面量"、E![]u8 catch "字面量"：结果是 []const u8（同 Zig 的合成类型）
    var buf = [_]u8{ 'h', 'i' };
    const some_name: ?[]u8 = buf[0..];
    const no_name: ?[]u8 = null;
    const n1 = some_name orelse "unknown";
    const n2 = no_name orelse "unknown";
    const n3 = mutable_or_fail(false, buf[0..]) catch "failed";
    io.println($"widen {n1} {n2} {n3}");
    const ro: ?[]const u8 = some_name; // ?[]u8 → ?[]const u8（只差 const，表示一样）
    io.println($"ro {ro.?}");
    io.println($"picked {#tag_name(pick(true) catch .green)} {#tag_name(pick(false) catch .red)}");
    io.println($"caught {digits_or_null("42") orelse 0} {if (digits_or_null("4x") == null) "null" else "?"} {(maybe_digits("7") catch null) orelse 0} {(maybe_digits("") catch null) orelse 9}");
}

fn mutable_or_fail(ok: bool, b: []u8) ParseError![]u8 {
    if (!ok) return error.bad;
    return b;
}

const Color = enum { red, green };

fn color_of(s: []const u8) ?Color {
    if (s == "r") return .red;
    if (s == "g") return .green; // ?Color 上直接写 .green
    return null;
}

// x catch null：结果是 ?T（同 Zig）；值本来就是可选的（E!?T）时 null 直接落上去，还是 ?T
fn digits_or_null(s: []const u8) ?u32 {
    return digits(s) catch null;
}

fn maybe_digits(s: []const u8) ParseError!?u32 {
    if (s.len == 0) return null;
    return digits(s) catch |err| return err;
}

// E!Color 上 if 的两支直接写 .red / .green（落到 Color 再包）
fn pick(warm: bool) ParseError!Color {
    return if (warm) .red else .green;
}

const ParseError = error{bad};

fn digits(s: []const u8) ParseError!u32 {
    var n: u32 = 0;
    for (s) |ch| {
        if (ch < '0' or ch > '9') return error.bad;
        n = n * 10 + (ch - '0');
    }
    return n;
}

// 走不到末尾的块经 break / continue 出去
fn count_until_bad(xs: []const []const u8) u32 {
    var n: u32 = 0;
    for (xs) |s| {
        _ = digits(s) catch {
            n += 0;
            break;
        };
        n += 1;
    }
    return n;
}

fn sum_digits(xs: []const []const u8) u32 {
    var total: u32 = 0;
    var i: usize = 0;
    while (i < xs.len) : (i += 1) {
        const v = digits(xs[i]) catch {
            _ = xs[i].len;
            continue;
        };
        total += v;
    }
    io.print($"{total - 7}+7=");
    return total;
}

fn parse_or_log(s: []const u8) u32 {
    const n = digits(s) catch { // 走不到末尾的块当 catch 的值：noreturn
        _ = s.len;
        return 0;
    };
    return n;
}
