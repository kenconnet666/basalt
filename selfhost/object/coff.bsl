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
    const run_encode: Fn() Error![]u8 = || => {
        const layout = try f.layout(&arena, true);
        const proc: u32 = 5; // 五个节符号后是本函数
        var calls = Bytes.init(&arena);
        for call in f.calls { (try relocation(&calls, layout.body_at + call.offset + 1, proc + 1 + call.symbol, 4)); } // REL32

        // UNWIND_INFO 版本 1。展开操作逆序，尾部补齐四字节。
        const stack = layout.stack;
        // 帧偏移只有四位（单位 16）。大于 240 时按固定 rsp 和分配量展开，
        // rbp 仍作调试变量基址，不将无法表示的偏移塞进 FrameOffset。
        const fp = stack <= 240;
        const small = stack <= 128;
        const scaled = stack / 8 <= 0xffff;
        const slots: u8 = (if (fp) 1 else 0) + (if (small) 1 else if (scaled) 2 else 3) + 1;
        var unwind = Bytes.init(&arena);
        try unwind.add(&.{ 1, layout.prologue, slots, if (fp) (stack as u8) | 5 else 0 });
        if (fp) (try unwind.add(&.{ layout.prologue, 3 })); // SET_FPREG
        try unwind.byte(layout.alloc_end);
        if (small) {
            try unwind.byte((((stack / 8 - 1) as u8) << 4) | 2); // ALLOC_SMALL
        } else if (scaled) {
            try unwind.byte(1); // ALLOC_LARGE，第二槽为分配的八字节单元数
            try unwind.word((stack / 8) as u16);
        } else {
            try unwind.byte(0x11); // ALLOC_LARGE，后两槽直接存字节数
            try unwind.dword(stack);
        }
        try unwind.add(&.{ 1, 0x50 }); // PUSH_NONVOL rbp
        try unwind.pad(4);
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
        const cv = try codeview.symbols(&arena, f, &layout, table, proc, &cv_refs);
        const sections = [_]Section{
            .{ .name = ".text", .body = layout.code, .relocs = calls.data(), .flags = 0x60500020 },
            .{ .name = ".xdata", .body = unwind.data(), .flags = 0x40300040 },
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
        for s in sections {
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
        for s in sections {
            try out.add(s.body);
            try out.add(s.relocs);
        }
        out.set32(8, out.pos());
        var names = Bytes.init(&arena);
        try names.dword(0);
        for s, i in sections, [0..) { (try symbol(&out, &names, s.name, (i + 1) as u16, true)); }
        try symbol(&out, &names, f.name, 1, false);
        for name in f.imports { (try symbol(&out, &names, name, 0, false)); }
        names.set32(0, names.pos());
        try out.add(names.data());
        return mem.dupe(a, u8, out.data()) catch return error.out_of_memory;
    };
    const outcome = run_encode();
    arena.deinit();
    return outcome;
}
