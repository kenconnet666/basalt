//*
链好的 Windows 程序再添两样（package.jsonc 的 "app"，build.md 第 4.8 节）：当窗口程序（双击不带控制台的黑窗口）、自己的图标。

    const out = try dress.dress(a, exe, .{ .window = true, .icon = ico });      // ico 是 .ico 文件的内容；空的不加

在链接器出来的文件上改，自己的链接器、lld 链的都一样：改可选头里的子系统；图标装进一个新的 .rsrc 节，接在最后
（节表留着的空位够一项；调试信息在 PDB 里，不受影响）。
*//
import std.core.collections.{List};
import std.core.mem;
import std.core.testing;

pub const Look = struct { window: bool = false, icon: []const u8 = "" };

const type_icon: u32 = 3; // RT_ICON：一种大小一份
const type_group: u32 = 14; // RT_GROUP_ICON：有哪些大小
const neutral: u32 = 0x409;

pub fn dress(a: mem.Allocator, exe: []const u8, look: Look) ![]u8 {
    if (exe.len < 0x40 or exe[0] != 'M' or exe[1] != 'Z') return error.not_a_program;
    const pe = get(exe, 0x3C);
    const opt = pe + 24;
    if (opt + 128 > exe.len or exe[pe] != 'P' or get16(exe, opt) != 0x20b) return error.not_a_program; // 只认 PE32+
    if (look.icon.len == 0) {
        const out = mem.dupe(a, u8, exe);
        if (look.window) mem.write(u16, out[opt + 68 ..].ptr, 2, .little);
        return out;
    }
    if (get(exe, opt + 112 + 16) != 0) return error.has_resources;
    const count = get16(exe, pe + 6) as usize;
    const table = opt + get16(exe, pe + 20) as usize;
    const at = table + 40 * count; // 新的一项写在这里
    var room = get(exe, opt + 60); // 头有多大：节的内容从这之后才开始
    var end: usize = 0; // 内存里排到哪了
    for i in [0..count) {
        const s = table + 40 * i;
        end = #max(end, get(exe, s + 12) + #max(get(exe, s + 8), get(exe, s + 16)));
        if (get(exe, s + 20) != 0) room = #min(room, get(exe, s + 20));
    }
    if (at + 40 > room) return error.no_room;
    const rva = mem.align_to(usize, end, get(exe, opt + 32));
    const body = try resources(a, look.icon, rva);
    defer mem.free(a, body);
    const file_align = get(exe, opt + 36);
    const from = mem.align_to(usize, exe.len, file_align);
    const size = mem.align_to(usize, body.len, file_align);

    const out = mem.alloc(a, u8, from + size);
    mem.copy(out[0..exe.len], exe);
    mem.set(out[exe.len..], 0);
    mem.copy(out[from .. from + body.len], body);
    if (look.window) mem.write(u16, out[opt + 68 ..].ptr, 2, .little);
    mem.write(u16, out[pe + 6 ..].ptr, (count + 1) as u16, .little);
    mem.set(out[at .. at + 40], 0);
    mem.copy(out[at .. at + 5], ".rsrc");
    put(out, at + 8, body.len);
    put(out, at + 12, rva);
    put(out, at + 16, size);
    put(out, at + 20, from);
    put(out, at + 36, 0x4000_0040); // 有初值的数据、能读
    put(out, opt + 8, get(out, opt + 8) + size);
    put(out, opt + 56, mem.align_to(usize, rva + body.len, get(exe, opt + 32)));
    put(out, opt + 64, 0); // 校验和：对不上时只有驱动在乎，写 0 是没算
    put(out, opt + 112 + 16, rva);
    put(out, opt + 112 + 20, body.len);
    return out;
}

// .ico 换成资源节的内容：类型 → 编号 → 语言三层目录，再是每份数据在哪，再是数据
fn resources(a: mem.Allocator, ico: []const u8, rva: usize) ![]u8 {
    if (ico.len < 6 or get16(ico, 0) != 0 or get16(ico, 2) != 1) return error.not_an_icon;
    const n = get16(ico, 4) as usize;
    if (n == 0 or n > 64 or ico.len < 6 + 16 * n) return error.not_an_icon;
    for i in [0..n) {
        const size = get(ico, 6 + 16 * i + 8);
        const at = get(ico, 6 + 16 * i + 12);
        if (size == 0 or at > ico.len or size > ico.len - at) return error.not_an_icon;
    }
    // 目录：根（两种类型）、图标的编号、组的编号、每份一层语言
    const names = 16 + 8 * 2;
    const groups = names + 16 + 8 * n;
    const langs = groups + 16 + 8;
    const entries = langs + (16 + 8) * (n + 1);
    const data = entries + 16 * (n + 1);
    var out = List(u8).init(a);
    defer out.deinit();
    out.resize(data, 0);
    const sub = 0x8000_0000; // 指着下一层目录
    directory(out.items, 0, &.{ .{ type_icon, sub | names }, .{ type_group, sub | groups } });
    put16(out.items, names + 14, n);
    for i in [0..n) {
        put(out.items, names + 16 + 8 * i, i + 1);
        put(out.items, names + 16 + 8 * i + 4, sub | (langs + 24 * i));
    }
    directory(out.items, groups, &.{.{ 1, sub | (langs + 24 * n) }});
    for i in [0 .. n + 1) { directory(out.items, langs + 24 * i, &.{.{ neutral, entries + 16 * i }}); }
    for i in [0..n) {
        const size = get(ico, 6 + 16 * i + 8);
        const at = get(ico, 6 + 16 * i + 12);
        piece(&out, entries + 16 * i, rva, ico[at .. at + size]);
    }
    // 组：同 .ico 开头的那张表，只是最后一项从“在文件哪里”换成编号
    var group = List(u8).init(a);
    defer group.deinit();
    group.append_slice(ico[0..6]);
    for i in [0..n) {
        group.append_slice(ico[6 + 16 * i .. 6 + 16 * i + 12]);
        group.push((i + 1) as u8);
        group.push(0);
    }
    piece(&out, entries + 16 * n, rva, group.items);
    return out.to_owned_slice();
}

// 一层目录：头十六个字节（编号的有几项），一项八个字节
fn directory(out: []u8, at: usize, entries: []const [2]usize) void {
    put16(out, at + 14, entries.len);
    for e, i in entries, [0..) {
        put(out, at + 16 + 8 * i, e[0]);
        put(out, at + 16 + 8 * i + 4, e[1]);
    }
}

// 一份数据接在后面（对齐到 8），在哪、多大写到 entry
fn piece(out: *List(u8), entry: usize, rva: usize, bytes: []const u8) void {
    while (out.items.len % 8 != 0) out.push(0);
    put(out.items, entry, rva + out.items.len);
    put(out.items, entry + 4, bytes.len);
    out.append_slice(bytes);
}

fn get(b: []const u8, at: usize) usize { return mem.read(u32, b[at..].ptr, .little) as usize; }
fn get16(b: []const u8, at: usize) u16 { return mem.read(u16, b[at..].ptr, .little); }
fn put(b: []u8, at: usize, v: usize) void { mem.write(u32, b[at..].ptr, v as u32, .little); }
fn put16(b: []u8, at: usize, v: usize) void { mem.write(u16, b[at..].ptr, v as u16, .little); }

// 一个最小的 PE32+：头、一个节
fn tiny(a: mem.Allocator) []u8 {
    const b = mem.alloc(a, u8, 0x600);
    mem.set(b, 0);
    mem.copy(b[0..2], "MZ");
    put(b, 0x3C, 0x40);
    mem.copy(b[0x40..0x42], "PE");
    put16(b, 0x46, 1);
    put16(b, 0x54, 240);
    const opt = 0x58;
    put16(b, opt, 0x20b);
    put(b, opt + 32, 0x1000);
    put(b, opt + 36, 0x200);
    put(b, opt + 56, 0x2000);
    put(b, opt + 60, 0x400);
    put16(b, opt + 68, 3);
    const s = opt + 240;
    mem.copy(b[s .. s + 5], ".text");
    put(b, s + 8, 0x123);
    put(b, s + 12, 0x1000);
    put(b, s + 16, 0x200);
    put(b, s + 20, 0x400);
    return b;
}

test "当窗口程序、加图标：子系统换了，新的一节接在最后，目录走得到每份图标" {
    const a = testing.allocator();
    const exe = tiny(a);
    defer mem.free(a, exe);
    const plain = try dress(a, exe, .{ .window = true });
    defer mem.free(a, plain);
    try #expect(plain.len == exe.len and get16(plain, 0x58 + 68) == 2);

    // 两份图标：一份 3 个字节、一份 5 个
    var ico: [6 + 32 + 8]u8 = undefined;
    mem.set(&ico, 0);
    put16(&ico, 2, 1);
    put16(&ico, 4, 2);
    for e, i in [_][2]usize{ .{ 3, 38 }, .{ 5, 41 } }, [0..) {
        put(&ico, 6 + 16 * i + 8, e[0]);
        put(&ico, 6 + 16 * i + 12, e[1]);
    }
    mem.copy(ico[38..], "abcdefgh");
    const out = try dress(a, exe, .{ .icon = &ico });
    defer mem.free(a, out);
    try #expect(get16(out, 0x58 + 68) == 3 and get16(out, 0x46) == 2);
    const rva = get(out, 0x58 + 128);
    try #expect(rva == 0x2000 and get(out, 0x58 + 56) == 0x3000);
    const res = out[0x600..];
    // 类型 3 → 编号 2 → 语言 → 数据
    const low = 0x7FFF_FFFF;
    const icons = get(res, 16 + 4) & low;
    try #expect(get(res, 16) == 3 and get16(res, icons + 14) == 2 and get(res, icons + 24) == 2);
    const lang = get(res, icons + 28) & low;
    const entry = get(res, lang + 20);
    const at = get(res, entry) - rva;
    try #expect(res[at .. at + get(res, entry + 4)] as []const u8 == "defgh");
    try #expect_error(error.not_an_icon, dress(a, exe, .{ .icon = "PNG" }));
    try #expect_error(error.has_resources, dress(a, out, .{ .icon = &ico }));
}
