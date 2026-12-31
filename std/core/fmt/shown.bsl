//*
打印时现写、不要内存的几样：多少字节、带千分位的数、一段文字重复几次。放进插值里用，宽度、对齐照常写：

    io.println($"{fmt.bytes(3_400_000):>10}  {fmt.grouped(1234567)}  {fmt.repeated("#", 20)}");
    // "   3.2 MiB  1,234,567  ####################"
*//
import std.core.io;
import std.core.mem;
import .parse.{parse_int};

/// 多少字节，挑合适的单位：512 B、1.5 KiB、3.2 MiB（1024 进一）；精度默认一位小数，{…:.2} 是两位
@also_called("human_size", "human_bytes", "size_text", "file_size", "format_bytes", "pretty_bytes", "filesize")
pub fn bytes(n: u64) Bytes {
    return .{ .n };
}

/// 带千分位的整数：1,234,567
@also_called("thousands", "with_commas", "comma", "group_digits")
pub fn grouped(n: i128) Grouped {
    return .{ .n };
}

/// text 写 n 遍：画条形、分隔线。要留着用的是 text.repeat(a, n)
pub fn repeated(text: []const u8, n: usize) Repeated {
    return .{ .text, .n };
}

pub const Bytes = struct {
    n: u64,

    /// 从文字读（命令行、配置里写的）："64MiB"、"1.5 GB"、"512k"、"4096"。KiB、MiB…… 和只写一个字母的（k、m、g）是 1024 进，
    /// KB、MB…… 是 1000 进；大小写不分。写错的、负的是 error.syntax，装不下是 error.overflow。
    /// 选项的类型写它就行：cache: fmt.Bytes = .{ .n = 256 << 20 }
    @also_called("from_text", "parse_bytes", "parse_size", "from_string")
    pub fn parse(text: []const u8) !Bytes {
        const s = text.trim();
        var i: usize = 0;
        while (i < s.len and (s[i] >= '0' and s[i] <= '9' or s[i] == '.')) i += 1;
        if (i == 0) return error.syntax;
        var unit = s[i..].trim();
        if (unit.len > 3) return error.syntax;
        if (unit.len != 0 and unit[^1] | 0x20 == 'b') unit = unit[0..^1] else if (unit.len > 1) return error.syntax; // Ki 不带 B 的不认
        const step: u64 = if (unit.len == 2 and unit[1] | 0x20 == 'i') 1024
            else if (unit.len == 1 and s[^1] | 0x20 == 'b') 1000
            else if (unit.len <= 1) 1024
            else return error.syntax;
        var scale: u128 = 1;
        if (unit.len != 0) {
            const k = "kmgtpe".index_of_byte(unit[0] | 0x20) ?? return error.syntax;
            for _ in [0 .. k + 1) { scale *= step; }
        }
        const whole = s[0..i].before(".");
        var n = (if (whole.len == 0) 0 else parse_int(u64, whole, 10) catch |e| return e) as u128 * scale;
        if (s[0..i].split_once(".")) |p| { // 小数不经浮点：1.5g 正好是 1536 MiB
            var top: u128 = 0;
            var bottom: u128 = 1;
            for c, k in p.tail, [0..) {
                if (c == '.') return error.syntax;
                if (k >= 18) continue; // 再细的不要了
                top = top * 10 + (c - '0');
                bottom *= 10;
            }
            n += scale * top / bottom;
        }
        if (n > ~(0 as u64)) return error.overflow;
        return .{ .n = n as u64 };
    }

    pub const json_text = true; // JSON、TOML 里是一段文字："64MiB"

    /// 一点不丢的写法，parse 读得回："64MiB"、"1500B"
    pub fn write_exact(self: Bytes, w: io.Writer) !void {
        for unit, k in [_][]const u8{ "EiB", "PiB", "TiB", "GiB", "MiB", "KiB" }, [0..) {
            const shift = (60 - k * 10) as u6;
            if (self.n != 0 and self.n & (((1 as u64) << shift) - 1) == 0) return w.print($"{self.n >> shift}{unit}");
        }
        return w.print($"{self.n}B");
    }

    pub fn format(self: Bytes, w: io.Writer, spec: Spec) !void {
        const units = [_][]const u8{ "B", "KiB", "MiB", "GiB", "TiB", "PiB", "EiB" };
        var size = self.n as f64;
        var k: usize = 0;
        while (size >= 1024 and k + 1 < units.len) : (k += 1) size /= 1024;
        const digits: u32 = if (k == 0) 0 else if (spec.has_precision) spec.precision else 1;
        // 1023.96 KiB 舍入成 1024.0：进到下一个单位
        if (digits == 1 and size >= 1023.95 and k + 1 < units.len) { size /= 1024; k += 1; }
        var buf: [32]u8 = undefined;
        var out = io.FixedWriter.init(&buf);
        try write_f64(out.writer(), size, .{ .has_precision = true, .precision = digits });
        try out.writer().write(" ");
        try out.writer().write(units[k]);
        var plain = spec;
        plain.has_precision = false;
        return write_str(w, out.written(), plain);
    }
};

pub const Grouped = struct {
    n: i128,

    pub fn format(self: Grouped, w: io.Writer, spec: Spec) !void {
        var buf: [64]u8 = undefined;
        var at = buf.len;
        var left: u128 = if (self.n < 0) (-(self.n + 1)) as u128 + 1 else self.n as u128;
        var digits: usize = 0;
        while (true) {
            if (digits != 0 and digits % 3 == 0) { at -= 1; buf[at] = ','; }
            at -= 1;
            buf[at] = '0' + (left % 10) as u8;
            digits += 1;
            left /= 10;
            if (left == 0) break;
        }
        if (self.n < 0) { at -= 1; buf[at] = '-'; } else if (spec.plus) { at -= 1; buf[at] = '+'; }
        var right = spec;
        if (right.align == 0) right.align = '>'; // 同别的数
        return write_str(w, buf[at..], right);
    }
};

pub const Repeated = struct {
    text: []const u8,
    n: usize,

    pub fn format(self: Repeated, w: io.Writer, spec: Spec) !void {
        const wide = self.text.len * self.n;
        const gap = if (spec.width as usize > wide) spec.width as usize - wide else 0;
        const before = switch (spec.align) { '>' => gap, '^' => gap / 2, else => 0 };
        const blank = [1]u8{' '};
        for _ in [0..before) { try w.write(&blank); }
        for _ in [0..self.n) { try w.write(self.text); }
        for _ in [before..gap) { try w.write(&blank); }
    }
};

import std.core.math.num;
import std.core.testing;

test "字节数、千分位、重复：单位、进位、对齐" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    try #expect(alloc_print(
        al, $"{bytes(0)}|{bytes(1023)}|{bytes(1536)}|{bytes(3_400_000)}|{bytes(1048575)}"
    ) == "0 B|1023 B|1.5 KiB|3.2 MiB|1.0 MiB");
    try #expect(alloc_print(
        al, $"[{bytes(1536):>10}] [{bytes(1536):<10}] {bytes(1536):.2}"
    ) == "[   1.5 KiB] [1.5 KiB   ] 1.50 KiB");
    try #expect(alloc_print(al, $"{bytes(num.max_of(u64))}") == "16.0 EiB");
    try #expect(alloc_print(
        al, $"{grouped(0)} {grouped(999)} {grouped(1000)} {grouped(-1234567)} [{grouped(12345):8}]"
    ) == "0 999 1,000 -1,234,567 [  12,345]");
    try #expect(alloc_print(
        al, $"[{repeated("=-", 3)}] [{repeated("#", 2):>4}] [{repeated("#", 0)}]"
    ) == "[=-=-=-] [  ##] []");
}

test "字节数从文字读：两种进位、小数、写回去一样；写错的、装不下的" {
    for x in [_].{ []const u8, u64 }{
        .{ "64MiB", 64 << 20 }, .{ "512k", 512 << 10 }, .{ "1.5 GB", 1_500_000_000 }, .{ "4096", 4096 }, .{ "10B", 10 },
        .{ "0.5g", 1 << 29 }, .{ "2Tb", 2_000_000_000_000 }
    } { try #expect((try Bytes.parse(x.0)).n == x.1); }
    for bad in [_][]const u8{ "", "MiB", "12 parsecs", "1.2.3k", "-5k", "5ki", "7xb" } {
        try #expect_error(error.syntax, Bytes.parse(bad));
    }
    try #expect_error(error.overflow, Bytes.parse("99999999EB"));
    var room: [32]u8 = undefined;
    for n in [_]u64{ 0, 1500, 64 << 20, 3 << 40, 1 << 60, ~(0 as u64) } {
        var w = io.FixedWriter.init(&room);
        try (Bytes{ .n }).write_exact(w.writer());
        try #expect((try Bytes.parse(w.written())).n == n);
    }
}
