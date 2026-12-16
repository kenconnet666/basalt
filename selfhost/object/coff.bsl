// AMD64 COFF。节符号排在前面，再写本函数和未定义的外部函数；时间戳置零。
import std.core.mem;
import .x64.{Bytes, Error, Function, prologue};
import .codeview;

const Section = struct {
    name: []const u8,
    body: []const u8,
    relocs: []const u8 = "",
    flags: u32,
};

fn fixed(o: *Bytes, name: []const u8) Error!void {
    try o.add(name);
    try o.zeros(8 - name.len);
}

fn symbol(o: *Bytes, names: *Bytes, name: []const u8, section: u16, local: bool) Error!void {
    if (name.len <= 8) {
        try fixed(o, name);
    } else {
        try o.dword(0);
        try o.dword(names.pos());
        try names.z(name);
    }
    try o.dword(0);
    try o.word(section);
    try o.word(if (local) 0 else 0x20);
    try o.byte(if (local) 3 else 2);
    try o.byte(0);
}

fn relocation(o: *Bytes, at: u32, sym: u32, kind: u16) Error!void {
    try o.dword(at);
    try o.dword(sym);
    try o.word(kind);
}

pub fn encode(a: mem.Allocator, f: *const Function) Error![]u8 {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const layout = try f.layout(&arena, true);
    const proc: u32 = 5; // 五个节符号后是本函数
    var calls = Bytes.init(&arena);
    for (f.calls) |call| try relocation(&calls, layout.body_at + call.offset + 1, proc + 1 + call.symbol, 4); // REL32

    // UNWIND_INFO 版本 1。展开操作逆序，尾部补齐四字节。
    const stack = layout.stack;
    const unwind = [_]u8{
        1, prologue as u8, 3, (stack / 16) * 16 + 5,
        prologue as u8, 3, // SET_FPREG
        5, ((stack / 8 - 1) << 4) | 2, // ALLOC_SMALL
        1, 0x50, 0, 0, // PUSH_NONVOL rbp
    };
    var pdata = Bytes.init(&arena);
    try pdata.dword(0);
    try pdata.dword(layout.size());
    try pdata.dword(0);
    var unwind_refs = Bytes.init(&arena);
    try relocation(&unwind_refs, 0, proc, 3); // ADDR32NB
    try relocation(&unwind_refs, 4, proc, 3);
    try relocation(&unwind_refs, 8, 1, 3); // .xdata

    var cv_refs = Bytes.init(&arena);
    const table = try codeview.types(&arena, f, &layout);
    const cv = try codeview.symbols(&arena, f, &layout, table.ids, proc, &cv_refs);
    const sections = [_]Section{
        .{ .name = ".text", .body = layout.code, .relocs = calls.data(), .flags = 0x60500020 },
        .{ .name = ".xdata", .body = &unwind, .flags = 0x40300040 },
        .{ .name = ".pdata", .body = pdata.data(), .relocs = unwind_refs.data(), .flags = 0x40300040 },
        .{ .name = ".debug$S", .body = cv, .relocs = cv_refs.data(), .flags = 0x42300040 },
        .{ .name = ".debug$T", .body = table.data, .flags = 0x42300040 },
    };
    var out = Bytes.init(&arena);
    try out.word(0x8664);
    try out.word(sections.len as u16);
    try out.zeros(8);
    try out.dword(proc + 1 + (f.imports.len as u32));
    try out.dword(0);
    var at: u32 = 20 + 40 * (sections.len as u32);
    for (sections) |s| {
        try fixed(&out, s.name);
        try out.zeros(8);
        try out.dword(s.body.len as u32);
        try out.dword(at);
        at += s.body.len as u32;
        try out.dword(if (s.relocs.len != 0) at else 0);
        at += s.relocs.len as u32;
        try out.dword(0);
        try out.word((s.relocs.len / 10) as u16);
        try out.word(0);
        try out.dword(s.flags);
    }
    for (sections) |s| {
        try out.add(s.body);
        try out.add(s.relocs);
    }
    out.set32(8, out.pos());
    var names = Bytes.init(&arena);
    try names.dword(0);
    for (sections, 0..) |s, i| try symbol(&out, &names, s.name, (i + 1) as u16, true);
    try symbol(&out, &names, f.name, 1, false);
    for (f.imports) |name| try symbol(&out, &names, name, 0, false);
    names.set32(0, names.pos());
    try out.add(names.data());
    return mem.dupe(a, u8, out.data()) catch return error.out_of_memory;
}
