// AMD64 COFF。节符号排在前面，再写本函数和未定义的外部函数；时间戳置零。
import std.core.mem;
import .x64.{Bytes, Error, Function};
import .codeview;

const Section = struct {
    name: []const u8,
    body: []const u8,
    relocs: []const u8 = "",
    flags: u32,
};

fn fixed(o: *Bytes, name: []const u8) Error!void {
    o.add(name) catch |err| return err;
    o.zeros(8 - name.len) catch |err| return err;
}

fn symbol(o: *Bytes, names: *Bytes, name: []const u8, section: u16, local: bool) Error!void {
    if (name.len <= 8) {
        fixed(o, name) catch |err| return err;
    } else {
        o.dword(0) catch |err| return err;
        o.dword(names.pos()) catch |err| return err;
        names.z(name) catch |err| return err;
    }
    o.dword(0) catch |err| return err;
    o.word(section) catch |err| return err;
    o.word(if (local) 0 else 0x20) catch |err| return err;
    o.byte(if (local) 3 else 2) catch |err| return err;
    o.byte(0) catch |err| return err;
}

fn relocation(o: *Bytes, at: u32, sym: u32, kind: u16) Error!void {
    o.dword(at) catch |err| return err;
    o.dword(sym) catch |err| return err;
    o.word(kind) catch |err| return err;
}

pub fn encode(a: mem.Allocator, f: *const Function) Error![]u8 {
    var arena = mem.Arena.init(a);
    const outcome: Error![]u8 = finish: {
        const layout = f.layout(&arena, true) catch |err| break :finish err;
        const proc: u32 = 5; // 五个节符号后是本函数
        var calls = Bytes.init(&arena);
        for (f.calls) |call| (relocation(&calls, layout.body_at + call.offset + 1, proc + 1 + call.symbol, 4) catch |err| break :finish err); // REL32

        // UNWIND_INFO 版本 1。展开操作逆序，尾部补齐四字节。
        const stack = layout.stack;
        // 帧偏移只有四位（单位 16）。大于 240 时按固定 rsp 和分配量展开，
        // rbp 仍作调试变量基址，不将无法表示的偏移塞进 FrameOffset。
        const fp = stack <= 240;
        const small = stack <= 128;
        const scaled = stack / 8 <= 0xffff;
        const slots: u8 = (if (fp) 1 else 0) + (if (small) 1 else if (scaled) 2 else 3) + 1;
        var unwind = Bytes.init(&arena);
        unwind.add(&.{ 1, layout.prologue, slots, if (fp) (stack as u8) | 5 else 0 }) catch |err| break :finish err;
        if (fp) (unwind.add(&.{ layout.prologue, 3 }) catch |err| break :finish err); // SET_FPREG
        unwind.byte(layout.alloc_end) catch |err| break :finish err;
        if (small) {
            unwind.byte((((stack / 8 - 1) as u8) << 4) | 2) catch |err| break :finish err; // ALLOC_SMALL
        } else if (scaled) {
            unwind.byte(1) catch |err| break :finish err; // ALLOC_LARGE，第二槽为分配的八字节单元数
            unwind.word((stack / 8) as u16) catch |err| break :finish err;
        } else {
            unwind.byte(0x11) catch |err| break :finish err; // ALLOC_LARGE，后两槽直接存字节数
            unwind.dword(stack) catch |err| break :finish err;
        }
        unwind.add(&.{ 1, 0x50 }) catch |err| break :finish err; // PUSH_NONVOL rbp
        unwind.pad(4) catch |err| break :finish err;
        var pdata = Bytes.init(&arena);
        pdata.dword(0) catch |err| break :finish err;
        pdata.dword(layout.size()) catch |err| break :finish err;
        pdata.dword(0) catch |err| break :finish err;
        var unwind_refs = Bytes.init(&arena);
        relocation(&unwind_refs, 0, proc, 3) catch |err| break :finish err; // ADDR32NB
        relocation(&unwind_refs, 4, proc, 3) catch |err| break :finish err;
        relocation(&unwind_refs, 8, 1, 3) catch |err| break :finish err; // .xdata

        var cv_refs = Bytes.init(&arena);
        const table = codeview.types(&arena, f, &layout) catch |err| break :finish err;
        const cv = codeview.symbols(&arena, f, &layout, table, proc, &cv_refs) catch |err| break :finish err;
        const sections = [_]Section{
            .{ .name = ".text", .body = layout.code, .relocs = calls.data(), .flags = 0x60500020 },
            .{ .name = ".xdata", .body = unwind.data(), .flags = 0x40300040 },
            .{ .name = ".pdata", .body = pdata.data(), .relocs = unwind_refs.data(), .flags = 0x40300040 },
            .{ .name = ".debug$S", .body = cv, .relocs = cv_refs.data(), .flags = 0x42300040 },
            .{ .name = ".debug$T", .body = table.data, .flags = 0x42300040 },
        };
        var out = Bytes.init(&arena);
        out.word(0x8664) catch |err| break :finish err;
        out.word(sections.len as u16) catch |err| break :finish err;
        out.zeros(8) catch |err| break :finish err;
        out.dword(proc + 1 + (f.imports.len as u32)) catch |err| break :finish err;
        out.dword(0) catch |err| break :finish err;
        var at: u32 = 20 + 40 * (sections.len as u32);
        for (sections) |s| {
            fixed(&out, s.name) catch |err| break :finish err;
            out.zeros(8) catch |err| break :finish err;
            out.dword(s.body.len as u32) catch |err| break :finish err;
            out.dword(at) catch |err| break :finish err;
            at += s.body.len as u32;
            out.dword(if (s.relocs.len != 0) at else 0) catch |err| break :finish err;
            at += s.relocs.len as u32;
            out.dword(0) catch |err| break :finish err;
            out.word((s.relocs.len / 10) as u16) catch |err| break :finish err;
            out.word(0) catch |err| break :finish err;
            out.dword(s.flags) catch |err| break :finish err;
        }
        for (sections) |s| {
            out.add(s.body) catch |err| break :finish err;
            out.add(s.relocs) catch |err| break :finish err;
        }
        out.set32(8, out.pos());
        var names = Bytes.init(&arena);
        names.dword(0) catch |err| break :finish err;
        for (sections, 0..) |s, i| (symbol(&out, &names, s.name, (i + 1) as u16, true) catch |err| break :finish err);
        symbol(&out, &names, f.name, 1, false) catch |err| break :finish err;
        for (f.imports) |name| (symbol(&out, &names, name, 0, false) catch |err| break :finish err);
        names.set32(0, names.pos());
        out.add(names.data()) catch |err| break :finish err;
        break :finish mem.dupe(a, u8, out.data()) catch break :finish error.out_of_memory;
    };
    arena.deinit();
    return outcome;
}
