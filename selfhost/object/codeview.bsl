// CodeView C13。过程签名、形参、栈槽和变量有效区间与代码共用同一份布局。
import std.core.mem;
import std.core.fmt;
import std.core.collections.{ArenaList};
import std.diag.sym.frame.{Scopes, coro_marker};
import std.diag.sym.codeview.{Annotation};
import .x64.{Bytes, Error, Function, Frame, Type, Line};

fn index_of(ty: Type, ids: []const u32) u32 {
    return switch (ty) {
        .i8 => 0x68, .u8 => 0x69, .i16 => 0x72, .u16 => 0x73,
        .i32 => 0x74, .u32 => 0x75, .i64 => 0x76, .u64 => 0x77,
        .composite => |id| ids[id],
    };
}

// 类型流按 LF_PADn 对齐，符号流按零对齐；字段列表内的每个子记录也要独立对齐。
fn type_pad(o: *Bytes) Error!void {
    while (o.pos() % 4 != 0) (o.byte(0xf0 + (4 - o.pos() % 4) as u8) catch |err| return err);
}

fn end_type(o: *Bytes, start: u32) Error!void {
    type_pad(o) catch |err| return err;
    if (o.pos() - start - 2 > 65535) return error.invalid_object;
    mem.write(u16, o.data()[start .. start + 2].ptr, (o.pos() - start - 2) as u16, .little);
}

fn numeric(o: *Bytes, value: u32) Error!void {
    if (value < 0x8000) {
        o.word(value as u16) catch |err| return err;
    } else {
        o.word(0x8004) catch |err| return err; // LF_ULONG
        o.dword(value) catch |err| return err;
    }
}

pub const Types = struct { data: []const u8, ids: []const u32, procedure_id: u32, inline_ids: []const u32 };

pub fn types(arena: *mem.Arena, f: *const Function, layout: *const Frame) Error!Types {
    var o = Bytes.init(arena);
    o.dword(4) catch |err| return err;
    const ids = mem.alloc(arena.allocator(), u32, f.types.len) catch |err| return err;
    var next: u32 = 0x1000; // 第一条用户类型记录，参数表和过程签名在末尾追加
    for def, i in f.types, [0..) {
        const shape = layout.types[i];
        if (def == .array) {
            const at = record(&o, 0x1503) catch |err| return err; // LF_ARRAY
            o.dword(index_of(def.array.element, ids[0..i])) catch |err| return err;
            o.dword(0x77) catch |err| return err; // x64 的下标类型
            numeric(&o, shape.size.bytes) catch |err| return err;
            o.byte(0) catch |err| return err;
            end_type(&o, at) catch |err| return err;
        } else {
            const rec = if (def == .structure) def.structure else def.overlay;
            const list = record(&o, 0x1203) catch |err| return err; // LF_FIELDLIST
            for field, j in rec.fields, [0..) {
                o.word(0x150d) catch |err| return err; // LF_MEMBER
                o.word(3) catch |err| return err;
                o.dword(index_of(field.ty, ids[0..i])) catch |err| return err;
                numeric(&o, shape.offsets[j]) catch |err| return err;
                o.z(field.name) catch |err| return err;
                type_pad(&o) catch |err| return err;
            }
            end_type(&o, list) catch |err| return err;
            const at = record(&o, if (def == .structure) 0x1505 else 0x1506) catch |err| return err;
            o.word(rec.fields.len as u16) catch |err| return err;
            o.word(0) catch |err| return err;
            o.dword(next) catch |err| return err;
            next += 1;
            if (def == .structure) (o.zeros(8) catch |err| return err); // 派生类和虚表，联合没有这两项
            numeric(&o, shape.size.bytes) catch |err| return err;
            o.z(rec.name) catch |err| return err;
            end_type(&o, at) catch |err| return err;
        }
        ids[i] = next;
        next += 1;
    }
    // 参数表和过程记录放在聚合之后，只引用已经定义的类型。
    if (layout.params > 16382) return error.invalid_object;
    o.word(6 + 4 * layout.params) catch |err| return err;
    o.word(0x1201) catch |err| return err; // LF_ARGLIST
    o.dword(layout.params) catch |err| return err;
    for v, i in f.locals[0..layout.params], [0..) { (o.dword(if (f.coroutine != null and i == 0) 0x603 else index_of(v.ty, ids)) catch |err| return err); } // T_64PVOID
    o.word(14) catch |err| return err;
    o.word(0x1008) catch |err| return err; // LF_PROCEDURE
    o.dword(if (f.coroutine != null) 3 else index_of(f.result, ids)) catch |err| return err; // 恢复函数返回 void
    o.word(0) catch |err| return err; // C 调用约定，无附加标志
    o.word(layout.params) catch |err| return err;
    o.dword(next) catch |err| return err;

    // 独立链接本对象时也必须有 IPI 流，LLDB 的原生 PDB 读取器需要它。
    const procedure_id = next + 2;
    function_id(&o, f.name, next + 1) catch |err| return err;
    next += 3;
    const inline_ids = mem.alloc(arena.allocator(), u32, f.inlinees.len) catch |err| return err;
    for origin, i in f.inlinees, [0..) {
        const args = record(&o, 0x1201) catch |err| return err; // LF_ARGLIST
        o.dword(origin.params.len as u32) catch |err| return err;
        for ty in origin.params { (o.dword(index_of(ty, ids)) catch |err| return err); }
        end_type(&o, args) catch |err| return err;
        const proc = record(&o, 0x1008) catch |err| return err; // LF_PROCEDURE
        o.dword(index_of(origin.result, ids)) catch |err| return err;
        o.word(0) catch |err| return err;
        o.word(origin.params.len as u16) catch |err| return err;
        o.dword(next) catch |err| return err;
        end_type(&o, proc) catch |err| return err;
        function_id(&o, origin.name, next + 1) catch |err| return err;
        inline_ids[i] = next + 2;
        next += 3;
    }
    return .{ .data = o.data(), .ids, .procedure_id, .inline_ids };
}

fn function_id(o: *Bytes, name: []const u8, procedure: u32) Error!void {
    const id = record(o, 0x1601) catch |err| return err; // LF_FUNC_ID，链接时移入 IPI 流
    o.dword(0) catch |err| return err;
    o.dword(procedure) catch |err| return err;
    o.z(name) catch |err| return err;
    end_type(o, id) catch |err| return err;
}

fn end_scope(o: *Bytes, inlined: bool) Error!void {
    o.word(2) catch |err| return err;
    o.word(if (inlined) 0x114e else 6) catch |err| return err; // S_INLINESITE_END / S_END
}

fn subsection(o: *Bytes, kind: u32) Error!u32 {
    o.dword(kind) catch |err| return err;
    o.dword(0) catch |err| return err;
    return o.pos();
}

fn finish(o: *Bytes, start: u32) Error!void {
    o.set32(start - 4, o.pos() - start);
    o.pad(4) catch |err| return err;
}

fn record(o: *Bytes, kind: u16) Error!u32 {
    const at = o.pos();
    o.word(0) catch |err| return err;
    o.word(kind) catch |err| return err;
    return at;
}

fn end_record(o: *Bytes, start: u32) Error!void {
    o.pad(4) catch |err| return err;
    if (o.pos() - start - 2 > 65535) return error.invalid_object;
    mem.write(u16, o.data()[start .. start + 2].ptr, (o.pos() - start - 2) as u16, .little);
}

// 同一个代码位置分开写节内偏移和节号。两个值都要重定位，链接器可能拼接前面的 .text。
fn location(o: *Bytes, rel: *Bytes, sym: u32, offset: u32) Error!void {
    rel.dword(o.pos()) catch |err| return err;
    rel.dword(sym) catch |err| return err;
    rel.word(11) catch |err| return err; // IMAGE_REL_AMD64_SECREL
    o.dword(offset) catch |err| return err;
    rel.dword(o.pos()) catch |err| return err;
    rel.dword(sym) catch |err| return err;
    rel.word(10) catch |err| return err; // IMAGE_REL_AMD64_SECTION
    o.word(0) catch |err| return err;
}

// CodeView 行表把内联体投影为外层的调用行，每个 S_INLINESITE 单独保存内层行号。
// 行和块都按地址前进，每层只记录自己执行的行和直接调用点，普通词法块沿用所属函数。
fn split_lines(arena: *mem.Arena, f: *const Function, layout: *const Frame) Error![]ArenaList(Line) {
    const blocks = layout.blocks;
    const lists = mem.alloc(arena.allocator(), ArenaList(Line), blocks.len + 1) catch |err| return err;
    const owners = mem.alloc(arena.allocator(), u32, lists.len) catch |err| return err;
    for *list in lists { list.* = arena.list(Line); }
    owners[0] = 0;
    var scopes = Scopes.init(blocks, layout.size()) catch return error.invalid_object;
    for row in f.lines {
        const offset = layout.body_at + row.offset;
        const before = scopes.seen;
        const active = scopes.at(offset);
        for block, seen in blocks[before..scopes.seen], [before + 1 ..) {
            const parent = owners[block.parent];
            if (block.site) |site| {
                lists[parent].push(.{ .offset, .line = site.call_line }) catch |err| return err;
                owners[seen] = seen as u32;
            } else owners[seen] = parent;
        }
        lists[owners[active]].push(.{ .offset, .line = row.line }) catch |err| return err;
    }
    return lists;
}

fn annotate(out: *Bytes, rows: []const Line, initial: u32, end: u32) Error!void {
    if (rows.len == 0) return error.invalid_object;
    var line = initial;
    var addr: u32 = 0; // 相对实体函数入口，嵌套调用也不改变基址
    for row in rows {
        if (row.offset < addr or row.offset >= end) return error.invalid_object;
        const step = Annotation.row(row.offset - addr, line, row.line) orelse return error.invalid_object;
        out.add(step.bytes[0..step.len]) catch |err| return err;
        addr = row.offset;
        line = row.line;
    }
    const last = Annotation.finish(end - addr) orelse return error.invalid_object;
    out.add(last.bytes[0..last.len]) catch |err| return err;
}

// 帧指针保存在 [rbp - slot]，解引用后再加字段偏移。与 LLVM 路径共用同一个读取器。
fn saved_variable(o: *Bytes, rel: *Bytes, sym: u32, slot: u32, name: []const u8, param: bool, ty: u32, offset: u32, start: u32, end: u32) Error!void {
    if (offset > 0x7fffffff or start >= end or end - start > 65535) return error.invalid_object;
    const local = record(o, 0x113e) catch |err| return err;
    o.dword(ty) catch |err| return err;
    o.word(if (param) 1 else 0) catch |err| return err;
    o.z(name) catch |err| return err;
    end_record(o, local) catch |err| return err;
    const range = record(o, 0x1177) catch |err| return err; // S_DEFRANGE_REGISTER_REL_INDIR
    o.word(334) catch |err| return err; // CV_AMD64_RBP
    o.word(0) catch |err| return err;
    o.dword(#bit_cast(u32, -(slot as i32))) catch |err| return err;
    o.dword(offset) catch |err| return err;
    location(o, rel, sym, start) catch |err| return err;
    o.word((end - start) as u16) catch |err| return err;
    end_record(o, range) catch |err| return err;
}

pub fn symbols(arena: *mem.Arena, f: *const Function, layout: *const Frame, table: Types, sym: u32, rel: *Bytes) Error![]const u8 {
    var o = Bytes.init(arena);
    o.dword(4) catch |err| return err;
    const header = subsection(&o, 0xf1) catch |err| return err;
    const compile = record(&o, 0x113c) catch |err| return err; // S_COMPILE3
    o.dword(0) catch |err| return err;
    o.word(0xd0) catch |err| return err;
    o.zeros(16) catch |err| return err;
    o.z("Basalt") catch |err| return err;
    end_record(&o, compile) catch |err| return err;
    finish(&o, header) catch |err| return err;

    const rows = split_lines(arena, f, layout) catch |err| return err;
    if (f.inlinees.len != 0) {
        const inlinees = subsection(&o, 0xf6) catch |err| return err; // DEBUG_S_INLINEELINES
        o.dword(0) catch |err| return err; // 不带附加文件表
        for origin, i in f.inlinees, [0..) {
            o.dword(table.inline_ids[i]) catch |err| return err;
            o.dword(origin.file * 8) catch |err| return err; // 每条无校验和的文件记录占八字节
            o.dword(origin.line) catch |err| return err;
        }
        finish(&o, inlinees) catch |err| return err;
    }
    const scope = subsection(&o, 0xf1) catch |err| return err;
    const proc = record(&o, 0x1147) catch |err| return err; // S_GPROC32_ID
    o.zeros(12) catch |err| return err;
    o.dword(layout.size()) catch |err| return err;
    o.dword(layout.prologue) catch |err| return err;
    o.dword(layout.epilogue_at) catch |err| return err;
    o.dword(table.procedure_id) catch |err| return err;
    location(&o, rel, sym, 0) catch |err| return err;
    o.byte(1) catch |err| return err; // 有帧指针
    o.z(f.name) catch |err| return err;
    end_record(&o, proc) catch |err| return err;

    const frame = record(&o, 0x1012) catch |err| return err; // S_FRAMEPROC
    o.dword(layout.stack + 8) catch |err| return err;
    o.zeros(18) catch |err| return err;
    o.dword(0x28000) catch |err| return err; // 局部变量和形参都用 RBP
    end_record(&o, frame) catch |err| return err;
    if (f.coroutine) |co| {
        const slot = f.locals[0].slot;
        for field in co.fields {
            saved_variable(&o, rel, sym, slot, field.name, field.param, index_of(field.ty, table.ids),
                field.offset, layout.body_at + field.start, layout.epilogue_at) catch |err| return err;
        }
        for at, i in co.states, [0..) {
            // 直接写有名标签，不必像 LLVM 的 CodeView 路径那样借用调试变量。
            const label = record(&o, 0x1105) catch |err| return err; // S_LABEL32
            location(&o, rel, sym, layout.body_at + at) catch |err| return err;
            o.byte(0) catch |err| return err;
            o.z(fmt.alloc_print(arena.allocator(), $"{coro_marker}{i}") catch |err| return err) catch |err| return err;
            end_record(&o, label) catch |err| return err;
        }
    }
    var scopes = Scopes.init(layout.blocks, layout.size()) catch return error.invalid_object;
    for v, i in f.locals, [0..) {
        if (f.coroutine != null and i < 2) continue;
        while (scopes.next(v.scope) catch return error.invalid_object) |event| {
            switch (event) {
                .enter => |block| {
                    if (block.site) |site| {
                        const at = record(&o, 0x114d) catch |err| return err; // S_INLINESITE
                        o.zeros(8) catch |err| return err;
                        o.dword(table.inline_ids[site.origin]) catch |err| return err;
                        annotate(&o, rows[scopes.active].items(), f.inlinees[site.origin].line, block.end as u32) catch |err| return err;
                        end_record(&o, at) catch |err| return err;
                        continue;
                    }
                    const at = record(&o, 0x1103) catch |err| return err; // S_BLOCK32
                    o.zeros(8) catch |err| return err; // 链接器填写父记录和结束记录的偏移
                    o.dword((block.end - block.begin) as u32) catch |err| return err;
                    location(&o, rel, sym, block.begin as u32) catch |err| return err;
                    o.byte(0) catch |err| return err;
                    end_record(&o, at) catch |err| return err;
                },
                .leave => |block| (end_scope(&o, block.site != null) catch |err| return err),
            }
        }
        const live = layout.ranges[i];
        const local = record(&o, 0x113e) catch |err| return err;
        o.dword(index_of(v.ty, table.ids)) catch |err| return err;
        o.word(if (v.param) 1 else 0) catch |err| return err;
        o.z(v.name) catch |err| return err;
        end_record(&o, local) catch |err| return err;
        const range = record(&o, 0x1142) catch |err| return err; // S_DEFRANGE_FRAMEPOINTER_REL
        o.dword(#bit_cast(u32, -(v.slot as i32))) catch |err| return err;
        location(&o, rel, sym, live.begin) catch |err| return err;
        o.word((live.end - live.begin) as u16) catch |err| return err;
        end_record(&o, range) catch |err| return err;
    }
    while (scopes.next(null) catch return error.invalid_object) |event| (end_scope(&o, event.leave.site != null) catch |err| return err);
    o.word(2) catch |err| return err;
    o.word(0x114f) catch |err| return err; // S_PROC_ID_END
    finish(&o, scope) catch |err| return err;

    const lines = subsection(&o, 0xf2) catch |err| return err;
    location(&o, rel, sym, 0) catch |err| return err;
    o.word(0) catch |err| return err;
    o.dword(layout.size()) catch |err| return err;
    o.dword(0) catch |err| return err; // 文件校验表中的偏移
    const count = (rows[0].len() as u32) + 1;
    o.dword(count) catch |err| return err;
    o.dword(12 + count * 8) catch |err| return err;
    o.dword(0) catch |err| return err;
    o.dword(f.line | 0x80000000) catch |err| return err;
    for row in rows[0].items() {
        o.dword(row.offset) catch |err| return err;
        o.dword(row.line | 0x80000000) catch |err| return err;
    }
    finish(&o, lines) catch |err| return err;
    const checksum = subsection(&o, 0xf4) catch |err| return err;
    var name_at: u32 = 1;
    for i in [0 .. f.other_sources.len + 1) {
        o.dword(name_at) catch |err| return err;
        o.dword(0) catch |err| return err; // 无校验和
        const path = if (i == 0) f.source else f.other_sources[i - 1];
        if (path.len >= 0xffffffff - name_at) return error.invalid_object;
        name_at += (path.len as u32) + 1;
    }
    finish(&o, checksum) catch |err| return err;
    const strings = subsection(&o, 0xf3) catch |err| return err;
    o.byte(0) catch |err| return err;
    o.z(f.source) catch |err| return err;
    for path in f.other_sources { (o.z(path) catch |err| return err); }
    finish(&o, strings) catch |err| return err;
    return o.data();
}
