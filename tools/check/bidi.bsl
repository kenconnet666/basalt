//*
拿 Unicode 官方的双向测试核对 std.core.text.bidi（两个文件由 tools/gen/ucd.py 下到 basalt-out/ucd-<版本>/）：

    basalt run tools/check/bidi.bsl --release -- basalt-out/ucd-17.0.0
*//

import std.core.mem;
import std.core.fmt;
import std.core.text;
import std.core.text.bidi;
import std.io;
import std.io.process;

// 每个类别挑一个字（BidiTest.txt 只写类别）；都不是括号
fn sample(name: []const u8) ?u32 {
    return switch (name) {
        "L" => 'a',
        "R" => 0x5D0,
        "AL" => 0x627,
        "EN" => '1',
        "ES" => '+',
        "ET" => '#',
        "AN" => 0x661,
        "CS" => ',',
        "NSM" => 0x300,
        "BN" => 0xAD,
        "B" => 0x2029,
        "S" => '\t',
        "WS" => ' ',
        "ON" => '!',
        "LRE" => 0x202A,
        "LRO" => 0x202D,
        "RLE" => 0x202B,
        "RLO" => 0x202E, "PDF" => 0x202C, "LRI" => 0x2066, "RLI" => 0x2067, "FSI" => 0x2068, "PDI" => 0x2069,
        else => null,
    };
}

const Checker = struct {
    arena: mem.Arena, // 一条用例的，跑完就清
    cases: usize = 0,
    failed: usize = 0,

    // 每个字的层级（x 是 X9 去掉的）和从左到右的次序
    fn check(self: *Checker, cps: []const u32, base: ?u8, want: []const u8, order: []const u8, at: usize) void {
        const a = self.arena.allocator();
        var s = self.arena.list(u8);
        var starts = self.arena.list(usize);
        for cp in cps {
            starts.push(s.len());
            var buf: [4]u8 = undefined;
            s.append_slice(buf[0..text.encode(cp, &buf)]);
        }
        const b = bidi.resolve(a, s.items(), base);
        defer b.deinit(a);
        var levels = self.arena.list(u8);
        if (b.paragraphs.len != 0)
            levels.append_slice(b.line_levels(a, b.paragraphs[0], .{ .start = 0, .end = s.len() }));
        const Item = struct { index: usize, level: u8 };
        var items = self.arena.list(Item);
        var got = self.arena.list(u8);
        for i, k in starts.items(), [0..) {
            if (k > 0) got.push(' ');
            if (b.classes[i] in .{ .rle, .lre, .rlo, .lro, .pdf, .bn }) {
                got.push('x');
                continue;
            }
            got.append_slice(fmt.alloc_print(a, $"{levels.items()[i]}"));
            items.push(.{ .index = k, .level = levels.items()[i] });
        }
        bidi.reorder(items.items(), |x| => x.level);
        var seen = self.arena.list(u8);
        for x, k in items.items(), [0..) {
            seen.append_slice(fmt.alloc_print(a, $"{if (k > 0) " " else ""}{x.index}"));
        }
        self.cases += 1;
        if (got.items() == want and seen.items() == order) return;
        self.failed += 1;
        if (self.failed <= 10)
            io.println($"line {at} base {base ?? 2}: levels {got.items()} want {want}; order {seen.items()} want {order}");
    }
};

fn character_tests(c: *Checker, a: mem.Allocator, path: []const u8) !void {
    const all = try io.read_file(io.blocking(), a, path);
    var line: usize = 0;
    var it = all.split("\n");
    while (it.next()) |l| {
        line += 1;
        if (l.len == 0 or l[0] == '#') continue;
        c.arena.reset();
        var f = l.split(";");
        var cps = c.arena.list(u32);
        var hex = f.next().!.split(" ");
        while (hex.next()) |h| cps.push(try fmt.parse_int(u32, h, 16));
        const base = f.next().!;
        _ = f.next();
        const levels = f.next().!;
        const order = f.next().!.trim();
        c.check(cps.items(), if (base == "2") null else base[0] - '0', levels, order, line);
    }
}

fn class_tests(c: *Checker, a: mem.Allocator, path: []const u8) !void {
    const all = try io.read_file(io.blocking(), a, path);
    var line: usize = 0;
    var levels: []const u8 = "";
    var order: []const u8 = "";
    var it = all.split("\n");
    while (it.next()) |l| {
        line += 1;
        if (l.len == 0 or l[0] == '#') continue;
        if (l.starts_with("@Levels:")) {
            levels = l["@Levels:".len..].trim();
            continue;
        }
        if (l.starts_with("@Reorder:")) {
            order = l["@Reorder:".len..].trim();
            continue;
        }
        if (l[0] == '@') continue;
        c.arena.reset();
        var f = l.split(";");
        var cps = c.arena.list(u32);
        var names = f.next().!.split(" ");
        while (names.next()) |n| cps.push(sample(n).!);
        const bits = try fmt.parse_int(u32, f.next().!.trim(), 10);
        if (bits & 1 != 0) c.check(cps.items(), null, levels, order, line);
        if (bits & 2 != 0) c.check(cps.items(), 0, levels, order, line);
        if (bits & 4 != 0) c.check(cps.items(), 1, levels, order, line);
    }
}

pub fn main() !void {
    const a = mem.c_allocator();
    var args = try process.args(a);
    defer args.deinit(a);
    if (args.list.len != 2) {
        io.eprintln("usage: bidi <ucd folder>");
        process.exit(2);
    }
    var c = Checker{ .arena = mem.Arena.init(a) };
    defer c.arena.deinit();
    try character_tests(&c, a, fmt.alloc_print(a, $"{args.list[1]}/BidiCharacterTest.txt"));
    io.println($"BidiCharacterTest: {c.cases} cases, {c.failed} failed");
    const cases = c.cases;
    const failed = c.failed;
    try class_tests(&c, a, fmt.alloc_print(a, $"{args.list[1]}/BidiTest.txt"));
    io.println($"BidiTest: {c.cases - cases} cases, {c.failed - failed} failed");
    if (c.failed != 0) process.exit(1);
}
