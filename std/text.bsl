//! 文字（std.md 第 5 节，自己写，参考 utf8proc）：[]const u8 就是 UTF-8。
//!
//!     var it = text.chars(s);
//!     while (it.next()) |cp| { … }             // 码点；不合法的字节给 U+FFFD
//!     if (text.first_invalid(s)) |at| { … }     // 要严格的：第一个不合法的字节在哪
//!     const w = text.width(s);                   // 终端里占几列（宽字符 2、组合符号 0）
//!
//! 边界：解码照 Unicode 的规矩拒绝过长的编码、代理区和大于 U+10FFFF 的；大小写只按 ASCII（结果和机器的区域设置无关）。
//! 还没做：按字素切（UAX #29）、规范化（NFC / NFD）、完整的大小写映射——要从 UCD 生成的完整的表；width 的表现在只有主要的区间。

import std.mem;

pub const replacement: u32 = 0xFFFD;

/// 一个一个码点地走；pos 是下一个码点的字节位置
pub const Chars = struct {
    s: []const u8,
    pos: usize = 0,

    pub fn next(self: *Chars) ?u32 {
        if (self.pos >= self.s.len) return null;
        const d = decode(self.s[self.pos..]);
        self.pos += d.len;
        return d.cp;
    }
};

pub fn chars(s: []const u8) Chars {
    return .{ .s = s };
}

/// 解一个码点：cp 和它占的字节数（不合法时 cp 是 U+FFFD、吃掉一个字节）
pub const Decoded = struct { cp: u32, len: usize, ok: bool };

pub fn decode(s: []const u8) Decoded {
    const bad = Decoded{ .cp = replacement, .len = 1, .ok = false };
    if (s.len == 0) return .{ .cp = replacement, .len = 0, .ok = false };
    const b0 = s[0] as u32;
    if (b0 < 0x80) return .{ .cp = b0, .len = 1, .ok = true };
    var n: usize = 0;
    var cp: u32 = 0;
    var min: u32 = 0;
    if (b0 & 0xE0 == 0xC0) {
        n = 2;
        cp = b0 & 0x1F;
        min = 0x80;
    } else if (b0 & 0xF0 == 0xE0) {
        n = 3;
        cp = b0 & 0x0F;
        min = 0x800;
    } else if (b0 & 0xF8 == 0xF0) {
        n = 4;
        cp = b0 & 0x07;
        min = 0x10000;
    } else {
        return bad;
    }
    if (s.len < n) return bad;
    for (1..n) |i| {
        const b = s[i] as u32;
        if (b & 0xC0 != 0x80) return bad;
        cp = (cp << 6) | (b & 0x3F);
    }
    if (cp < min or cp > 0x10FFFF or (cp >= 0xD800 and cp < 0xE000)) return bad; // 过长的编码、太大、代理区
    return .{ .cp = cp, .len = n, .ok = true };
}

/// 第一个不合法的字节在哪（都合法是 null）
pub fn first_invalid(s: []const u8) ?usize {
    var i: usize = 0;
    while (i < s.len) {
        const d = decode(s[i..]);
        if (!d.ok) return i;
        i += d.len;
    }
    return null;
}

/// 码点的个数（不合法的字节各算一个 U+FFFD）
pub fn count(s: []const u8) usize {
    var it = chars(s);
    var n: usize = 0;
    while (it.next()) |_| n += 1;
    return n;
}

/// 一个码点编成 UTF-8，写进 buf；返回占了几个字节（不合法的码点写 U+FFFD）
pub fn encode(cp_in: u32, buf: *[4]u8) usize {
    var cp = cp_in;
    if (cp > 0x10FFFF or (cp >= 0xD800 and cp < 0xE000)) cp = replacement;
    if (cp < 0x80) {
        buf[0] = cp as u8;
        return 1;
    }
    if (cp < 0x800) {
        buf[0] = (0xC0 | (cp >> 6)) as u8;
        buf[1] = (0x80 | (cp & 0x3F)) as u8;
        return 2;
    }
    if (cp < 0x10000) {
        buf[0] = (0xE0 | (cp >> 12)) as u8;
        buf[1] = (0x80 | ((cp >> 6) & 0x3F)) as u8;
        buf[2] = (0x80 | (cp & 0x3F)) as u8;
        return 3;
    }
    buf[0] = (0xF0 | (cp >> 18)) as u8;
    buf[1] = (0x80 | ((cp >> 12) & 0x3F)) as u8;
    buf[2] = (0x80 | ((cp >> 6) & 0x3F)) as u8;
    buf[3] = (0x80 | (cp & 0x3F)) as u8;
    return 4;
}

/// ASCII 的大写→小写（新分配的一份；非 ASCII 的字节照拷）
pub fn to_lower_ascii(a: mem.Allocator, s: []const u8) mem.Error![]u8 {
    const out = try mem.dupe(a, u8, s);
    for (out) |*c| if (c.* >= 'A' and c.* <= 'Z') c.* = c.* + 32;
    return out;
}

pub fn to_upper_ascii(a: mem.Allocator, s: []const u8) mem.Error![]u8 {
    const out = try mem.dupe(a, u8, s);
    for (out) |*c| if (c.* >= 'a' and c.* <= 'z') c.* = c.* - 32;
    return out;
}

/// 不分 ASCII 大小写地比
pub fn eql_ignore_case_ascii(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, 0..) |x, i| {
        const y = b[i];
        const lx = if (x >= 'A' and x <= 'Z') x + 32 else x;
        const ly = if (y >= 'A' and y <= 'Z') y + 32 else y;
        if (lx != ly) return false;
    }
    return true;
}

/// 一个码点在终端里占几列：控制字符、组合符号、零宽的 0，东亚的宽字符、全角、emoji 2，别的 1
pub fn char_width(cp: u32) u8 {
    if (cp == 0 or cp < 0x20 or (cp >= 0x7F and cp < 0xA0)) return 0;
    if (in(cp, &zero_width)) return 0;
    if (in(cp, &wide)) return 2;
    return 1;
}

/// 一段字在终端里占几列
pub fn width(s: []const u8) usize {
    var it = chars(s);
    var w: usize = 0;
    while (it.next()) |cp| w += char_width(cp) as usize;
    return w;
}

const Range = struct { lo: u32, hi: u32 };

fn in(cp: u32, table: []const Range) bool {
    var lo: usize = 0;
    var hi: usize = table.len;
    while (lo < hi) { // 二分：表按 lo 排好、不重叠
        const mid = (lo + hi) / 2;
        if (cp < table[mid].lo) hi = mid else if (cp > table[mid].hi) lo = mid + 1 else return true;
    }
    return false;
}

// 组合符号、零宽的（UCD 的 Mn / Me / Cf 里主要的区间；完整的表以后从 UCD 生成）
const zero_width = [_]Range{
    .{ .lo = 0x0300, .hi = 0x036F }, .{ .lo = 0x0483, .hi = 0x0489 }, .{ .lo = 0x0591, .hi = 0x05BD }, .{ .lo = 0x0610, .hi = 0x061A },
    .{ .lo = 0x064B, .hi = 0x065F }, .{ .lo = 0x0E31, .hi = 0x0E31 }, .{ .lo = 0x0E34, .hi = 0x0E3A }, .{ .lo = 0x1AB0, .hi = 0x1AFF },
    .{ .lo = 0x1DC0, .hi = 0x1DFF }, .{ .lo = 0x200B, .hi = 0x200F }, .{ .lo = 0x2028, .hi = 0x202E }, .{ .lo = 0x2060, .hi = 0x2064 },
    .{ .lo = 0x20D0, .hi = 0x20FF }, .{ .lo = 0xFE00, .hi = 0xFE0F }, .{ .lo = 0xFE20, .hi = 0xFE2F }, .{ .lo = 0xFEFF, .hi = 0xFEFF },
    .{ .lo = 0xE0100, .hi = 0xE01EF },
};

// 东亚的宽字符、全角、emoji（UAX #11 的 W / F 里主要的区间）
const wide = [_]Range{
    .{ .lo = 0x1100, .hi = 0x115F }, .{ .lo = 0x231A, .hi = 0x231B }, .{ .lo = 0x2329, .hi = 0x232A }, .{ .lo = 0x23E9, .hi = 0x23EC },
    .{ .lo = 0x25FD, .hi = 0x25FE }, .{ .lo = 0x2614, .hi = 0x2615 }, .{ .lo = 0x2648, .hi = 0x2653 }, .{ .lo = 0x26AA, .hi = 0x26AB },
    .{ .lo = 0x2705, .hi = 0x2705 }, .{ .lo = 0x2E80, .hi = 0x303E }, .{ .lo = 0x3041, .hi = 0x33FF }, .{ .lo = 0x3400, .hi = 0x4DBF },
    .{ .lo = 0x4E00, .hi = 0x9FFF }, .{ .lo = 0xA000, .hi = 0xA4CF }, .{ .lo = 0xA960, .hi = 0xA97F }, .{ .lo = 0xAC00, .hi = 0xD7A3 },
    .{ .lo = 0xF900, .hi = 0xFAFF }, .{ .lo = 0xFE10, .hi = 0xFE19 }, .{ .lo = 0xFE30, .hi = 0xFE6F }, .{ .lo = 0xFF00, .hi = 0xFF60 },
    .{ .lo = 0xFFE0, .hi = 0xFFE6 }, .{ .lo = 0x16FE0, .hi = 0x16FE4 }, .{ .lo = 0x17000, .hi = 0x18CFF }, .{ .lo = 0x1B000, .hi = 0x1B2FF },
    .{ .lo = 0x1F004, .hi = 0x1F004 }, .{ .lo = 0x1F0CF, .hi = 0x1F0CF }, .{ .lo = 0x1F18E, .hi = 0x1F18E }, .{ .lo = 0x1F191, .hi = 0x1F19A },
    .{ .lo = 0x1F200, .hi = 0x1F251 }, .{ .lo = 0x1F300, .hi = 0x1F64F }, .{ .lo = 0x1F680, .hi = 0x1F6FF }, .{ .lo = 0x1F7E0, .hi = 0x1F7EB },
    .{ .lo = 0x1F90C, .hi = 0x1F9FF }, .{ .lo = 0x1FA70, .hi = 0x1FAFF }, .{ .lo = 0x20000, .hi = 0x2FFFD }, .{ .lo = 0x30000, .hi = 0x3FFFD },
};
