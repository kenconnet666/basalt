// 终端发来的字节换成一件件事：键、鼠标、粘贴（表照 crossterm 的 event/sys/unix/parse.rs，MIT）
import std.core.text;
import .index.{Size};

pub const Event = union(enum) {
    key: Key,
    mouse: Mouse,
    paste: []const u8, // 一整段；到下一次 next 为止有效
    resize: Size,
};

@derive(.eq)
pub const Code = union(enum) {
    char: u21,
    f: u8, // F1 是 1
    enter, escape, tab, backspace, delete, insert, up, down, left, right, home, end, page_up, page_down,
};

@derive(.eq)
pub const Key = struct {
    code: Code,
    ctrl: bool = false,
    alt: bool = false,
    shift: bool = false, // 字的大小写已经在字里了，不算；方向键、tab 这些才有

    /// 打出来的字（码点）；没按着 ctrl、alt，也不是方向键那些——收打的字用它：if (k.typed()) |c| s.print($"{c:c}")
    @also_called("text", "char", "character", "rune", "to_char")
    pub fn typed(self: Key) ?u32 {
        return if (self.code is .char c and !self.ctrl and !self.alt) c else null;
    }

    /// 是不是这个键：k.is("q")、k.is("ctrl+c")、k.is("shift+tab")、k.is("up")。名字写错是编译错误
    pub fn is(self: Key, comptime name: []const u8) bool {
        const want = comptime key_named(name);
        return self == want;
    }
};

pub const Mouse = struct {
    kind: enum { down, up, drag, wheel_up, wheel_down },
    button: enum { left, middle, right, none } = .none,
    column: u16, // 从 0 起，同 Page
    row: u16,
    ctrl: bool = false,
    alt: bool = false,
    shift: bool = false,
};

fn key_named(name: []const u8) Key {
    var k = Key{ .code = .enter };
    var rest = name;
    while (true) {
        if (rest.len > 5 and rest.starts_with("ctrl+")) { k.ctrl = true; rest = rest[5..]; }
        else if (rest.len > 4 and rest.starts_with("alt+")) { k.alt = true; rest = rest[4..]; }
        else if (rest.len > 6 and rest.starts_with("shift+")) { k.shift = true; rest = rest[6..]; }
        else break;
    }
    if (rest == "space") { k.code = .{ .char = ' ' }; return k; }
    if (rest == "esc") { k.code = .escape; return k; }
    if (rest.len > 1 and rest[0] == 'f' and rest[1] >= '1' and rest[1] <= '9') {
        k.code = .{ .f = if (rest.len == 2) rest[1] - '0' else (rest[1] - '0') * 10 + rest[2] - '0' };
        return k;
    }
    for f in #fields(Code) {
        if (comptime f.type == void) if (rest == f.name) { k.code = #union_init(Code, f.name); return k; }
    }
    const c = text.decode(rest);
    if (!c.ok or c.len != rest.len) #panic($"no key is called '{name}'");
    k.code = .{ .char = c.cp as u21 };
    return k;
}

/// 从头解出一件事：more 是还没到齐，skip 是这么多个字节不认得，paste 是一段粘贴从这以后开始
pub const Got = union(enum) { more, skip: usize, event: struct { used: usize, event: Event }, paste: usize };

fn key(used: usize, code: Code, mods: u32 = 0) Got {
    return .{ .event = .{ .used, .event = .{ .key = .{
        .code, .shift = mods & 1 != 0, .alt = mods & 2 != 0, .ctrl = mods & 4 != 0
    } } } };
}

pub fn decode(s: []const u8) Got {
    if (s.len == 0) return .more;
    const c = s[0];
    if (c == 0x1b) {
        if (s.len == 1) return key(1, .escape);
        if (s[1] == '[') return csi(s);
        if (s[1] == 'O') return if (s.len == 2) .more else ss3(s[2]);
        if (s[1] == 0x1b) return key(1, .escape); // 连着按的 Esc，或者 Alt 加方向键的老写法：先给一个 Esc
        return switch (decode(s[1..])) { // Alt 加一个键
            .event => |x| if (x.event is .key k) .{ .event = .{
                .used = x.used + 1,
                .event = .{ .key = .{ ..k, .alt = true } }
            } }
                else .{ .skip = 1 },
            .more => .more,
            else => .{ .skip = 1 },
        };
    }
    return switch (c) {
        '\r', '\n' => key(1, .enter),
        '\t' => key(1, .tab),
        0x7f, 0x08 => key(1, .backspace),
        0 => key(1, .{ .char = ' ' }, 4),
        in [0x01..0x07], 0x0b, 0x0c, in [0x0e..0x1a] => key(1, .{ .char = c - 1 + 'a' }, 4),
        in [0x1c..0x1f] => key(1, .{ .char = c - 0x1c + '\\' }, 4),
        else => letter(s),
    };
}

fn letter(s: []const u8) Got {
    if (s[0] >= 0x80 and s[0] < 0xc2 or s[0] > 0xf4) return .{ .skip = 1 }; // 当不了 UTF-8 的头一个字节
    const want: usize = if (s[0] < 0x80) 1 else if (s[0] >= 0xf0) 4 else if (s[0] >= 0xe0) 3 else 2;
    if (s.len < want) return .more;
    const c = text.decode(s);
    if (!c.ok) return .{ .skip = 1 };
    return key(c.len, .{ .char = c.cp as u21 });
}

fn arrow(c: u8) ?Code {
    return switch (c) {
        'A' => .up, 'B' => .down, 'C' => .right, 'D' => .left, 'H' => .home, 'F' => .end,
        in ['P'..'S'] => .{ .f = c - 'P' + 1 },
        else => null,
    };
}

fn ss3(c: u8) Got {
    if (c == 'M') return key(3, .enter); // 小键盘的回车
    return key(3, arrow(c) ?? return .{ .skip = 3 });
}

// ESC [ 数;数 字母
fn csi(s: []const u8) Got {
    var i: usize = 2;
    while (i < s.len and !(s[i] >= 0x40 and s[i] <= 0x7e and !(i == 2 and s[i] == '['))) i += 1;
    if (i >= s.len) return if (s.len > 40) .{ .skip = 1 } else .more;
    const used = i + 1;
    if (s[2] == '[') return if (s[i] >= 'A' and s[i] <= 'E') key(used, .{ .f = s[i] - 'A' + 1 }) else .{ .skip = used }; // Linux 的控制台
    if (s[2] == '<') return mouse(s[3..i], s[i] == 'M', used);
    var n = [_]u32{ 0, 0 };
    var which: usize = 0;
    for ch in s[2..i] {
        if (ch == ';') {
            which += 1;
            if (which > 1) break;
        } else if (ch >= '0' and ch <= '9') n[which] = n[which] *% 10 +% (ch - '0') else break;
    }
    const mods = if (n[1] > 0) n[1] - 1 else 0;
    if (arrow(s[i])) |code| return key(used, code, mods);
    return switch (s[i]) {
        'Z' => key(used, .tab, 1),
        'u' => key(used, special(n[0]), mods), // 带修饰键的字（kitty 的协议、xterm 的 modifyOtherKeys）
        '~' => switch (n[0]) {
            200 => .{ .paste = used },
            1, 7 => key(used, .home, mods), 2 => key(used, .insert, mods), 3 => key(used, .delete, mods),
            4, 8 => key(used, .end, mods), 5 => key(used, .page_up, mods), 6 => key(used, .page_down, mods),
            in [11..15] => key(used, .{ .f = (n[0] - 10) as u8 }, mods),
            in [17..21] => key(used, .{ .f = (n[0] - 11) as u8 }, mods),
            23, 24 => key(used, .{ .f = (n[0] - 12) as u8 }, mods),
            else => .{ .skip = used },
        },
        else => .{ .skip = used },
    };
}

fn special(n: u32) Code {
    return switch (n) {
        13 => .enter,
        9 => .tab,
        27 => .escape,
        127 => .backspace,
        else => .{ .char = #min(n, 0x10ffff) as u21 }
    };
}

// SGR 的鼠标：按钮和修饰键;列;行，M 是按下、m 是松开
fn mouse(s: []const u8, down: bool, used: usize) Got {
    var n = [_]u32{ 0, 0, 0 };
    var which: usize = 0;
    for ch in s {
        if (ch == ';') { which += 1; if (which > 2) return .{ .skip = used }; }
        else if (ch >= '0' and ch <= '9') n[which] = n[which] *% 10 +% (ch - '0')
        else return .{ .skip = used };
    }
    if (which != 2 or n[1] == 0 or n[2] == 0) return .{ .skip = used };
    var m = Mouse{
        .kind = if (n[0] & 64 != 0) (if (n[0] & 1 == 0) .wheel_up else .wheel_down)
            else if (n[0] & 32 != 0) .drag else if (down) .down else .up,
        .column = (n[1] - 1) as u16, .row = (n[2] - 1) as u16,
        .shift = n[0] & 4 != 0, .alt = n[0] & 8 != 0, .ctrl = n[0] & 16 != 0
    };
    if (n[0] & 64 == 0) m.button = switch (n[0] & 3) { 0 => .left, 1 => .middle, 2 => .right, else => .none };
    return .{ .event = .{ .used, .event = .{ .mouse = m } } };
}

test "键：字、控制键、方向键、修饰键、功能键、鼠标" {
    const pairs = .{
        .{ "q", "q" },
        .{ "中", "中" },
        .{ "\r", "enter" },
        .{ "\x7f", "backspace" },
        .{ "\x03", "ctrl+c" },
        .{ "\x1b[A", "up" },
        .{ "\x1bOB", "down" }, .{ "\x1b[1;5C", "ctrl+right" }, .{ "\x1b[Z", "shift+tab" }, .{ "\x1bx", "alt+x" },
        .{ "\x1b[5~", "page_up" },
        .{ "\x1b[3;2~", "shift+delete" },
        .{ "\x1b[15~", "f5" },
        .{ "\x1b[24~", "f12" },
        .{ "\x1bOP", "f1" },
        .{ "\x1b", "escape" }, .{ "\x00", "ctrl+space" }, .{ "\x1b[97;5u", "ctrl+a" }, .{ " ", "space" }
    };
    for p in pairs {
        const got = decode(p.0);
        try #expect(got is .event);
        try #expect(got.event.used == p.0.len and got.event.event.key.is(p.1));
    }
    try #expect(decode("\x1b[1;") is .more and decode("\xe4\xb8") is .more and decode("\x1b[200~abc").paste == 6);
    try #expect(decode("\x1b[99~").skip == 5 and decode("\xff").skip == 1);
    const m = decode("\x1b[<16;5;3M").event.event.mouse;
    try #expect(m.kind == .down and m.button == .left and m.column == 4 and m.row == 2 and m.ctrl);
    try #expect(decode("\x1b[<65;1;1M").event.event.mouse.kind == .wheel_down);
}
