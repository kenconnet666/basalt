// ELF64 小端、ET_REL、EM_X86_64。节号和符号号各有自己的编号空间。
// 采用 RELA：调用的 -4 加数直接写进重定位项，代码和调试记录里的占位值保持为零。
import std.core.mem;
import std.core.fmt;
import std.core.mem.leb128;
import std.core.collections.{List};
import std.diag.sym.dwarf_write as dw;
import std.diag.sym.frame.{Scopes, coro_marker};
import .x64.{Bytes, Error, Function, Frame, Type};

const Section = struct {
    name: []const u8,
    body: []const u8,
    kind: u32 = 1,
    flags: u64 = 0,
    alignment: u64 = 1,
    link: u32 = 0,
    info: u32 = 0,
    entry: u64 = 0,
};

fn symbol(o: *Bytes, name: u32, info: u8, section: u16, size: u64) Error!void {
    o.dword(name) catch |cause| return cause;
    o.byte(info) catch |cause| return cause;
    o.byte(0) catch |cause| return cause;
    o.word(section) catch |cause| return cause;
    o.quad(0) catch |cause| return cause;
    o.quad(size) catch |cause| return cause;
}

fn rela(o: *Bytes, at: u64, sym: u32, kind: u32, addend: i64) Error!void {
    o.quad(at) catch |cause| return cause;
    o.dword(kind) catch |cause| return cause;
    o.dword(sym) catch |cause| return cause;
    o.quad(#bit_cast(u64, addend)) catch |cause| return cause;
}

// CIE 用 zR、pcrel|sdata4。每次改变 rsp/rbp 都在指令结束处更新 CFA，包含尾声。
fn unwind(arena: *mem.Arena, layout: *const Frame, rel: *Bytes) Error![]const u8 {
    var o = Bytes.init(arena);
    o.dword(0) catch |cause| return cause;
    o.dword(0) catch |cause| return cause;
    o.byte(1) catch |cause| return cause;
    o.z("zR") catch |cause| return cause;
    o.add(&.{ 1, 0x78, 16, 1, 0x1b }) catch |cause| return cause; // 指令步长 1、栈步长 -8、返回地址寄存器 RIP
    o.add(&.{ 0x0c, 7, 8, 0x90, 1 }) catch |cause| return cause; // CFA = rsp + 8，返回地址在 CFA - 8
    o.pad(8) catch |cause| return cause;
    o.set32(0, o.pos() - 4);
    const fde = o.pos();
    o.dword(0) catch |cause| return cause;
    o.dword(o.pos()) catch |cause| return cause; // 从本字段向前回到 CIE
    rela(rel, o.pos(), 1, 2, 0) catch |cause| return cause; // R_X86_64_PC32 → .text
    o.dword(0) catch |cause| return cause;
    o.dword(layout.size()) catch |cause| return cause;
    o.byte(0) catch |cause| return cause;
    o.add(&.{ 0x41, 0x0e, 16, 0x86, 2 }) catch |cause| return cause; // push rbp
    var at: u8 = 1;
    if (layout.alloc_end < layout.fp_end) {
        o.add(&.{ 0x40 + layout.alloc_end - at, 0x0e }) catch |cause| return cause; // sub 后 CFA = rsp + 栈大小 + 16
        var buf: leb128.Buffer = undefined;
        const len = leb128.encode_unsigned(&buf, layout.stack + 16);
        o.add(buf[0..len]) catch |cause| return cause;
        at = layout.alloc_end;
    }
    // 从 rbp 生效到 pop rbp，CFA 不随逐页探测循环里的 rsp 变化。
    o.add(&.{ 0x40 + layout.fp_end - at, 0x0c, 6, 16 }) catch |cause| return cause;
    o.byte(4) catch |cause| return cause; // DW_CFA_advance_loc4
    o.dword(layout.size() - 1 - layout.fp_end) catch |cause| return cause;
    o.add(&.{ 0x0c, 7, 8, 0xc6 }) catch |cause| return cause;
    o.pad(8) catch |cause| return cause;
    o.set32(fde, o.pos() - fde - 4);
    return o.data();
}

// 同一个编译单元中每种整数只写一次。索引按实际使用顺序分配，不依赖枚举序号。
const TypeTable = struct {
    data: []dw.Type,
    ids: []u32,
    len: u32 = 0,

    fn intern(self: *TypeTable, ty: Type) u32 {
        if (ty == .composite) return self.ids[ty.composite];
        const name = #tag_name(ty);
        for (self.data[0..self.len], 0..) |existing, i| if (existing.kind == .base and existing.name == name) return i as u32;
        const index = self.len;
        self.data[index] = .{ .name, .size = ty.width(), .encoding = if (ty.signed()) dw.enc_signed else dw.enc_unsigned };
        self.len += 1;
        return index;
    }
};

fn debug_info(arena: *mem.Arena, f: *const Function, layout: *const Frame, info_rel: *Bytes, line_rel: *Bytes) Error!dw.Sections {
    const a = arena.allocator();
    var types = TypeTable{ .data = mem.alloc(a, dw.Type, f.types.len + 8) catch |cause| return cause, .ids = mem.alloc(a, u32, f.types.len) catch |cause| return cause };
    for (f.types, 0..) |def, i| {
        const shape = layout.types[i];
        var ty = dw.Type{ .size = shape.size.bytes };
        if (def == .array) {
            ty.kind = .array;
            ty.target = types.intern(def.array.element);
            ty.count = def.array.count;
        } else {
            const rec = if (def == .structure) def.structure else def.overlay;
            const fields = mem.alloc(a, dw.Member, rec.fields.len) catch |cause| return cause;
            for (rec.fields, 0..) |field, j| {
                fields[j] = .{ .name = field.name, .type_index = types.intern(field.ty), .offset = shape.offsets[j] };
            }
            ty.kind = if (def == .structure) .structure else .overlay;
            ty.members = fields;
            ty.name = rec.name;
        }
        types.ids[i] = types.len;
        types.data[types.len] = ty;
        types.len += 1;
    }
    var vars = arena.list(dw.Var);
    var labels = arena.list(dw.Label);
    if (f.coroutine) |co| {
        const base = -16 - (f.locals[0].slot as i64);
        for (co.fields) |field| {
            vars.push(.{ .name = field.name, .type_index = types.intern(field.ty), .frame_offset = base,
                .is_param = field.param, .indirect = field.offset,
                .live = .{ .begin = layout.body_at + field.start, .end = layout.epilogue_at } }) catch |cause| return cause;
        }
        for (co.states, 0..) |at, i| {
            labels.push(.{ .name = fmt.alloc_print(a, $"{coro_marker}{i}") catch |cause| return cause, .offset = layout.body_at + at }) catch |cause| return cause;
        }
    }
    for (f.locals, 0..) |v, i| {
        if (f.coroutine != null and i < 2) continue;
        const live = layout.ranges[i];
        vars.push(.{ .name = v.name, .type_index = types.intern(v.ty), .frame_offset = -16 - (v.slot as i64), .is_param = v.param, .scope = v.scope, .live = .{ .begin = live.begin, .end = live.end } }) catch |cause| return cause;
    }
    var origins = arena.list(dw.Inlinee);
    for (f.inlinees) |origin| (origins.push(.{ .name = origin.name, .file = origin.file, .line = origin.line, .result_type = types.intern(origin.result) }) catch |cause| return cause);
    const funcs = [_]dw.Func{.{ .labels = labels.items(), .inlinees = origins.items(), .name = f.name, .low = 0, .size = layout.size(), .line = f.line, .result_type = if (f.coroutine != null) null else types.intern(f.result), .vars = vars.items(), .blocks = layout.blocks }};
    var rows = arena.list(dw.Row);
    rows.push(.{ .addr = 0, .line = f.line }) catch |cause| return cause;
    // 行号属于最内层的内联函数。离开它后，恢复外层的文件而不是继续沿用上一行。
    const owners = mem.alloc(a, u32, f.blocks.len + 1) catch |cause| return cause;
    owners[0] = 0;
    for (f.blocks, 1..) |block, id| owners[id] = if (block.site) |site| f.inlinees[site.origin].file else owners[block.parent];
    var scopes = Scopes.init(f.blocks, f.body.len) catch return error.invalid_object;
    for (f.lines) |row| {
        const active = scopes.at(row.offset);
        rows.push(.{ .addr = layout.body_at + row.offset, .file = owners[active], .line = row.line }) catch |cause| return cause;
    }
    rows.push(.{ .addr = layout.size(), .line = 0, .end_sequence = true }) catch |cause| return cause;
    var files = arena.list(dw.File);
    files.push(.{ .name = f.source }) catch |cause| return cause;
    for (f.other_sources) |path| (files.push(.{ .name = path }) catch |cause| return cause);
    const unit = dw.Unit{ .name = f.source, .files = files.items(), .types = types.data[0..types.len], .funcs = &funcs, .rows = rows.items() };
    var refs: List(dw.Fixup) = .{};
    const outcome: Error!dw.Sections = finish: {
        const sections = dw.encode_relocatable(a, &unit, &refs) catch |err| {
            if (err == error.invalid_range or err == error.invalid_type) break :finish error.invalid_object;
            break :finish error.out_of_memory;
        };
        for (refs.items) |r| {
            const target: u32 = switch (r.target) { .text => 1, .abbrev => 2, .line => 3, .loclists => 4 };
            // R_X86_64_64 写运行地址，R_X86_64_32 写合并后调试段的节内偏移。
            rela(if (r.section == .info) info_rel else line_rel, r.offset, target, if (r.target == .text) 1 else 10, r.addend as i64) catch |cause| break :finish cause;
        }
        break :finish sections;
    };
    refs.deinit(a);
    return outcome;
}

const symtab: u32 = 10;

fn reloc_section(name: []const u8, rel: *const Bytes, target: u32) Section {
    return .{ .name, .body = rel.data(), .kind = 4, .flags = 0x40, .alignment = 8, .link = symtab, .info = target, .entry = 24 };
}

pub fn encode(a: mem.Allocator, f: *const Function) Error![]u8 {
    var arena = mem.Arena.init(a);
    const outcome: Error![]u8 = finish: {
        const layout = f.layout(&arena, false) catch |cause| break :finish cause;
        var symbols = Bytes.init(&arena);
        var strings = Bytes.init(&arena);
        strings.byte(0) catch |cause| break :finish cause;
        symbols.zeros(24) catch |cause| break :finish cause;
        for ([_]u16{ 1, 3, 5, 12 }) |idx| (symbol(&symbols, 0, 3, idx, 0) catch |cause| break :finish cause);
        symbol(&symbols, strings.pos(), 0x12, 1, layout.size()) catch |cause| break :finish cause;
        strings.z(f.name) catch |cause| break :finish cause;
        for (f.imports) |name| {
            symbol(&symbols, strings.pos(), 0x10, 0, 0) catch |cause| break :finish cause;
            strings.z(name) catch |cause| break :finish cause;
        }
        var calls = Bytes.init(&arena);
        // R_X86_64_PLT32 的 P 是位移首字节，而 call 的基准在位移之后。
        for (f.calls) |call| (rela(&calls, layout.body_at + call.offset + 1, 6 + call.symbol, 4, -4) catch |cause| break :finish cause);
        var eh_rel = Bytes.init(&arena);
        const eh = unwind(&arena, &layout, &eh_rel) catch |cause| break :finish cause;
        var info_rel = Bytes.init(&arena);
        var line_rel = Bytes.init(&arena);
        const dbg = debug_info(&arena, f, &layout, &info_rel, &line_rel) catch |cause| break :finish cause;
        const sections = [_]Section{
            .{ .name = ".text", .body = layout.code, .flags = 6, .alignment = 16 },
            .{ .name = ".eh_frame", .body = eh, .flags = 2, .alignment = 8 },
            .{ .name = ".debug_abbrev", .body = dbg.abbrev },
            .{ .name = ".debug_info", .body = dbg.info },
            .{ .name = ".debug_line", .body = dbg.line },
            reloc_section(".rela.text", &calls, 1),
            reloc_section(".rela.eh_frame", &eh_rel, 2),
            reloc_section(".rela.debug_info", &info_rel, 4),
            reloc_section(".rela.debug_line", &line_rel, 5),
            .{ .name = ".symtab", .body = symbols.data(), .kind = 2, .alignment = 8, .link = 11, .info = 5, .entry = 24 },
            .{ .name = ".strtab", .body = strings.data(), .kind = 3 },
            .{ .name = ".debug_loclists", .body = dbg.loclists },
            .{ .name = ".note.GNU-stack", .body = "" },
            .{ .name = ".shstrtab", .body = "", .kind = 3 },
        };
        var names = Bytes.init(&arena);
        names.byte(0) catch |cause| break :finish cause;
        for (sections) |s| (names.z(s.name) catch |cause| break :finish cause);
        var out = Bytes.init(&arena);
        out.add(&.{ 0x7f, 'E', 'L', 'F', 2, 1, 1 }) catch |cause| break :finish cause;
        out.zeros(9) catch |cause| break :finish cause;
        out.word(1) catch |cause| break :finish cause;
        out.word(62) catch |cause| break :finish cause;
        out.dword(1) catch |cause| break :finish cause;
        out.zeros(28) catch |cause| break :finish cause;
        out.word(64) catch |cause| break :finish cause;
        out.zeros(4) catch |cause| break :finish cause;
        out.word(64) catch |cause| break :finish cause;
        out.word((sections.len + 1) as u16) catch |cause| break :finish cause;
        out.word(sections.len as u16) catch |cause| break :finish cause;
        var headers = Bytes.init(&arena);
        headers.zeros(64) catch |cause| break :finish cause;
        var key: u32 = 1;
        for (sections, 0..) |s, i| {
            const body = if (i + 1 == sections.len) names.data() else s.body;
            out.pad(s.alignment as u32) catch |cause| break :finish cause;
            headers.dword(key) catch |cause| break :finish cause;
            headers.dword(s.kind) catch |cause| break :finish cause;
            headers.quad(s.flags) catch |cause| break :finish cause;
            headers.quad(0) catch |cause| break :finish cause;
            headers.quad(out.pos()) catch |cause| break :finish cause;
            headers.quad(body.len) catch |cause| break :finish cause;
            headers.dword(s.link) catch |cause| break :finish cause;
            headers.dword(s.info) catch |cause| break :finish cause;
            headers.quad(s.alignment) catch |cause| break :finish cause;
            headers.quad(s.entry) catch |cause| break :finish cause;
            key += (s.name.len as u32) + 1;
            out.add(body) catch |cause| break :finish cause;
        }
        out.pad(8) catch |cause| break :finish cause;
        mem.write(u64, out.data()[40..48].ptr, out.pos(), .little);
        out.add(headers.data()) catch |cause| break :finish cause;
        break :finish mem.dupe(a, u8, out.data()) catch break :finish error.out_of_memory;
    };
    arena.deinit();
    return outcome;
}
