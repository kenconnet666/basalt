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
    while (o.pos() % 4 != 0) (try o.byte(0xf0 + (4 - o.pos() % 4) as u8));
}

fn end_type(o: *Bytes, start: u32) Error!void {
    try type_pad(o);
    if (o.pos() - start - 2 > 65535) return error.invalid_object;
    mem.write(u16, o.data()[start .. start + 2].ptr, (o.pos() - start - 2) as u16, .little);
}

fn numeric(o: *Bytes, value: u32) Error!void {
    if (value < 0x8000) {
        try o.word(value as u16);
    } else {
        try o.word(0x8004); // LF_ULONG
        try o.dword(value);
    }
}

pub const Types = struct { data: []const u8, ids: []const u32, procedure_id: u32, inline_ids: []const u32 };

pub fn types(arena: *mem.Arena, f: *const Function, layout: *const Frame) Error!Types {
    var o = Bytes.init(arena);
    try o.dword(4);
    const ids = try mem.alloc(arena.allocator(), u32, f.types.len);
    var next: u32 = 0x1000; // 第一条用户类型记录，参数表和过程签名在末尾追加
    for def, i in f.types, [0..) {
        const shape = layout.types[i];
        if (def == .array) {
            const at = try record(&o, 0x1503); // LF_ARRAY
            try o.dword(index_of(def.array.element, ids[0..i]));
            try o.dword(0x77); // x64 的下标类型
            try numeric(&o, shape.size.bytes);
            try o.byte(0);
            try end_type(&o, at);
        } else {
            const rec = if (def == .structure) def.structure else def.overlay;
            const list = try record(&o, 0x1203); // LF_FIELDLIST
            for field, j in rec.fields, [0..) {
                try o.word(0x150d); // LF_MEMBER
                try o.word(3);
                try o.dword(index_of(field.ty, ids[0..i]));
                try numeric(&o, shape.offsets[j]);
                try o.z(field.name);
                try type_pad(&o);
            }
            try end_type(&o, list);
            const at = try record(&o, if (def == .structure) 0x1505 else 0x1506);
            try o.word(rec.fields.len as u16);
            try o.word(0);
            try o.dword(next);
            next += 1;
            if (def == .structure) (try o.zeros(8)); // 派生类和虚表，联合没有这两项
            try numeric(&o, shape.size.bytes);
            try o.z(rec.name);
            try end_type(&o, at);
        }
        ids[i] = next;
        next += 1;
    }
    // 参数表和过程记录放在聚合之后，只引用已经定义的类型。
    if (layout.params > 16382) return error.invalid_object;
    try o.word(6 + 4 * layout.params);
    try o.word(0x1201); // LF_ARGLIST
    try o.dword(layout.params);
    for v, i in f.locals[0..layout.params], [0..) { (try o.dword(if (f.coroutine != null and i == 0) 0x603 else index_of(v.ty, ids))); } // T_64PVOID
    try o.word(14);
    try o.word(0x1008); // LF_PROCEDURE
    try o.dword(if (f.coroutine != null) 3 else index_of(f.result, ids)); // 恢复函数返回 void
    try o.word(0); // C 调用约定，无附加标志
    try o.word(layout.params);
    try o.dword(next);

    // 独立链接本对象时也必须有 IPI 流，LLDB 的原生 PDB 读取器需要它。
    const procedure_id = next + 2;
    try function_id(&o, f.name, next + 1);
    next += 3;
    const inline_ids = try mem.alloc(arena.allocator(), u32, f.inlinees.len);
    for origin, i in f.inlinees, [0..) {
        const args = try record(&o, 0x1201); // LF_ARGLIST
        try o.dword(origin.params.len as u32);
        for ty in origin.params { (try o.dword(index_of(ty, ids))); }
        try end_type(&o, args);
        const proc = try record(&o, 0x1008); // LF_PROCEDURE
        try o.dword(index_of(origin.result, ids));
        try o.word(0);
        try o.word(origin.params.len as u16);
        try o.dword(next);
        try end_type(&o, proc);
        try function_id(&o, origin.name, next + 1);
        inline_ids[i] = next + 2;
        next += 3;
    }
    return .{ .data = o.data(), .ids, .procedure_id, .inline_ids };
}

fn function_id(o: *Bytes, name: []const u8, procedure: u32) Error!void {
    const id = try record(o, 0x1601); // LF_FUNC_ID，链接时移入 IPI 流
    try o.dword(0);
    try o.dword(procedure);
    try o.z(name);
    try end_type(o, id);
}

fn end_scope(o: *Bytes, inlined: bool) Error!void {
    try o.word(2);
    try o.word(if (inlined) 0x114e else 6); // S_INLINESITE_END / S_END
}

fn subsection(o: *Bytes, kind: u32) Error!u32 {
    try o.dword(kind);
    try o.dword(0);
    return o.pos();
}

fn finish(o: *Bytes, start: u32) Error!void {
    o.set32(start - 4, o.pos() - start);
    try o.pad(4);
}

fn record(o: *Bytes, kind: u16) Error!u32 {
    const at = o.pos();
    try o.word(0);
    try o.word(kind);
    return at;
}

fn end_record(o: *Bytes, start: u32) Error!void {
    try o.pad(4);
    if (o.pos() - start - 2 > 65535) return error.invalid_object;
    mem.write(u16, o.data()[start .. start + 2].ptr, (o.pos() - start - 2) as u16, .little);
}

// 同一个代码位置分开写节内偏移和节号。两个值都要重定位，链接器可能拼接前面的 .text。
fn location(o: *Bytes, rel: *Bytes, sym: u32, offset: u32) Error!void {
    try rel.dword(o.pos());
    try rel.dword(sym);
    try rel.word(11); // IMAGE_REL_AMD64_SECREL
    try o.dword(offset);
    try rel.dword(o.pos());
    try rel.dword(sym);
    try rel.word(10); // IMAGE_REL_AMD64_SECTION
    try o.word(0);
}

// CodeView 行表把内联体投影为外层的调用行，每个 S_INLINESITE 单独保存内层行号。
// 行和块都按地址前进，每层只记录自己执行的行和直接调用点，普通词法块沿用所属函数。
fn split_lines(arena: *mem.Arena, f: *const Function, layout: *const Frame) Error![]ArenaList(Line) {
    const blocks = layout.blocks;
    const lists = try mem.alloc(arena.allocator(), ArenaList(Line), blocks.len + 1);
    const owners = try mem.alloc(arena.allocator(), u32, lists.len);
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
                try lists[parent].push(.{ .offset, .line = site.call_line });
                owners[seen] = seen as u32;
            } else owners[seen] = parent;
        }
        try lists[owners[active]].push(.{ .offset, .line = row.line });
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
        try out.add(step.bytes[0..step.len]);
        addr = row.offset;
        line = row.line;
    }
    const last = Annotation.finish(end - addr) orelse return error.invalid_object;
    try out.add(last.bytes[0..last.len]);
}

// 帧指针保存在 [rbp - slot]，解引用后再加字段偏移。与 LLVM 路径共用同一个读取器。
fn saved_variable(o: *Bytes, rel: *Bytes, sym: u32, slot: u32, name: []const u8, param: bool, ty: u32, offset: u32, start: u32, end: u32) Error!void {
    if (offset > 0x7fffffff or start >= end or end - start > 65535) return error.invalid_object;
    const local = try record(o, 0x113e);
    try o.dword(ty);
    try o.word(if (param) 1 else 0);
    try o.z(name);
    try end_record(o, local);
    const range = try record(o, 0x1177); // S_DEFRANGE_REGISTER_REL_INDIR
    try o.word(334); // CV_AMD64_RBP
    try o.word(0);
    try o.dword(#bit_cast(u32, -(slot as i32)));
    try o.dword(offset);
    try location(o, rel, sym, start);
    try o.word((end - start) as u16);
    try end_record(o, range);
}

pub fn symbols(arena: *mem.Arena, f: *const Function, layout: *const Frame, table: Types, sym: u32, rel: *Bytes) Error![]const u8 {
    var o = Bytes.init(arena);
    try o.dword(4);
    const header = try subsection(&o, 0xf1);
    const compile = try record(&o, 0x113c); // S_COMPILE3
    try o.dword(0);
    try o.word(0xd0);
    try o.zeros(16);
    try o.z("Basalt");
    try end_record(&o, compile);
    try finish(&o, header);

    const rows = try split_lines(arena, f, layout);
    if (f.inlinees.len != 0) {
        const inlinees = try subsection(&o, 0xf6); // DEBUG_S_INLINEELINES
        try o.dword(0); // 不带附加文件表
        for origin, i in f.inlinees, [0..) {
            try o.dword(table.inline_ids[i]);
            try o.dword(origin.file * 8); // 每条无校验和的文件记录占八字节
            try o.dword(origin.line);
        }
        try finish(&o, inlinees);
    }
    const scope = try subsection(&o, 0xf1);
    const proc = try record(&o, 0x1147); // S_GPROC32_ID
    try o.zeros(12);
    try o.dword(layout.size());
    try o.dword(layout.prologue);
    try o.dword(layout.epilogue_at);
    try o.dword(table.procedure_id);
    try location(&o, rel, sym, 0);
    try o.byte(1); // 有帧指针
    try o.z(f.name);
    try end_record(&o, proc);

    const frame = try record(&o, 0x1012); // S_FRAMEPROC
    try o.dword(layout.stack + 8);
    try o.zeros(18);
    try o.dword(0x28000); // 局部变量和形参都用 RBP
    try end_record(&o, frame);
    if (f.coroutine) |co| {
        const slot = f.locals[0].slot;
        for field in co.fields {
            try saved_variable(&o, rel, sym, slot, field.name, field.param, index_of(field.ty, table.ids),
                field.offset, layout.body_at + field.start, layout.epilogue_at);
        }
        for at, i in co.states, [0..) {
            // 直接写有名标签，不必像 LLVM 的 CodeView 路径那样借用调试变量。
            const label = try record(&o, 0x1105); // S_LABEL32
            try location(&o, rel, sym, layout.body_at + at);
            try o.byte(0);
            try o.z(try fmt.alloc_print(arena.allocator(), $"{coro_marker}{i}"));
            try end_record(&o, label);
        }
    }
    var scopes = Scopes.init(layout.blocks, layout.size()) catch return error.invalid_object;
    for v, i in f.locals, [0..) {
        if (f.coroutine != null and i < 2) continue;
        while (scopes.next(v.scope) catch return error.invalid_object) |event| {
            switch (event) {
                .enter => |block| {
                    if (block.site) |site| {
                        const at = try record(&o, 0x114d); // S_INLINESITE
                        try o.zeros(8);
                        try o.dword(table.inline_ids[site.origin]);
                        try annotate(&o, rows[scopes.active].items(), f.inlinees[site.origin].line, block.end as u32);
                        try end_record(&o, at);
                        continue;
                    }
                    const at = try record(&o, 0x1103); // S_BLOCK32
                    try o.zeros(8); // 链接器填写父记录和结束记录的偏移
                    try o.dword((block.end - block.begin) as u32);
                    try location(&o, rel, sym, block.begin as u32);
                    try o.byte(0);
                    try end_record(&o, at);
                },
                .leave => |block| (try end_scope(&o, block.site != null)),
            }
        }
        const live = layout.ranges[i];
        const local = try record(&o, 0x113e);
        try o.dword(index_of(v.ty, table.ids));
        try o.word(if (v.param) 1 else 0);
        try o.z(v.name);
        try end_record(&o, local);
        const range = try record(&o, 0x1142); // S_DEFRANGE_FRAMEPOINTER_REL
        try o.dword(#bit_cast(u32, -(v.slot as i32)));
        try location(&o, rel, sym, live.begin);
        try o.word((live.end - live.begin) as u16);
        try end_record(&o, range);
    }
    while (scopes.next(null) catch return error.invalid_object) |event| (try end_scope(&o, event.leave.site != null));
    try o.word(2);
    try o.word(0x114f); // S_PROC_ID_END
    try finish(&o, scope);

    const lines = try subsection(&o, 0xf2);
    try location(&o, rel, sym, 0);
    try o.word(0);
    try o.dword(layout.size());
    try o.dword(0); // 文件校验表中的偏移
    const count = (rows[0].len() as u32) + 1;
    try o.dword(count);
    try o.dword(12 + count * 8);
    try o.dword(0);
    try o.dword(f.line | 0x80000000);
    for row in rows[0].items() {
        try o.dword(row.offset);
        try o.dword(row.line | 0x80000000);
    }
    try finish(&o, lines);
    const checksum = try subsection(&o, 0xf4);
    var name_at: u32 = 1;
    for i in [0 .. f.other_sources.len + 1) {
        try o.dword(name_at);
        try o.dword(0); // 无校验和
        const path = if (i == 0) f.source else f.other_sources[i - 1];
        if (path.len >= 0xffffffff - name_at) return error.invalid_object;
        name_at += (path.len as u32) + 1;
    }
    try finish(&o, checksum);
    const strings = try subsection(&o, 0xf3);
    try o.byte(0);
    try o.z(f.source);
    for path in f.other_sources { (try o.z(path)); }
    try finish(&o, strings);
    return o.data();
}
