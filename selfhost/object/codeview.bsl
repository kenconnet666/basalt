// CodeView C13。过程签名、形参、栈槽和变量有效区间与代码共用同一份布局。
import std.core.mem;
import std.diag.sym.frame.{Scopes};
import .x64.{Bytes, Error, Function, Frame, Type};

fn index_of(ty: Type, ids: []const u32) u32 {
    return switch (ty) {
        .i8 => 0x68, .u8 => 0x69, .i16 => 0x72, .u16 => 0x73,
        .i32 => 0x74, .u32 => 0x75, .i64 => 0x76, .u64 => 0x77,
        .composite => |id| ids[id],
    };
}

// 类型流按 LF_PADn 对齐，符号流按零对齐；字段列表内的每个子记录也要独立对齐。
fn type_pad(o: *Bytes) Error!void {
    while (o.pos() % 4 != 0) try o.byte(0xf0 + (4 - o.pos() % 4) as u8);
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

pub const Types = struct { data: []const u8, ids: []const u32, procedure: u32 };

pub fn types(arena: *mem.Arena, f: *const Function, layout: *const Frame) Error!Types {
    var o = Bytes.init(arena);
    try o.dword(4);
    const ids = try mem.alloc(arena.allocator(), u32, f.types.len);
    var next: u32 = 0x1000; // 第一条用户类型记录，参数表和过程签名在末尾追加
    for (f.types, 0..) |def, i| {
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
            for (rec.fields, 0..) |field, j| {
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
            if (def == .structure) try o.zeros(8); // 派生类和虚表，联合没有这两项
            try numeric(&o, shape.size.bytes);
            try o.z(rec.name);
            try end_type(&o, at);
        }
        ids[i] = next;
        next += 1;
    }
    // 参数表和过程记录放在聚合之后，只引用已经定义的类型。
    try o.word(6 + 4 * layout.params);
    try o.word(0x1201); // LF_ARGLIST
    try o.dword(layout.params);
    for (f.locals[0..layout.params]) |v| try o.dword(index_of(v.ty, ids));
    try o.word(14);
    try o.word(0x1008); // LF_PROCEDURE
    try o.dword(index_of(f.result, ids));
    try o.word(0); // C 调用约定，无附加标志
    try o.word(layout.params);
    try o.dword(next);

    return .{ .data = o.data(), .ids, .procedure = next + 1 };
}

fn end_scope(o: *Bytes) Error!void {
    try o.word(2);
    try o.word(6); // S_END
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

    const scope = try subsection(&o, 0xf1);
    const proc = try record(&o, 0x1110); // S_GPROC32
    try o.zeros(12);
    try o.dword(layout.size());
    try o.dword(layout.prologue);
    try o.dword(layout.epilogue_at);
    try o.dword(table.procedure);
    try location(&o, rel, sym, 0);
    try o.byte(1); // 有帧指针
    try o.z(f.name);
    try end_record(&o, proc);

    const frame = try record(&o, 0x1012); // S_FRAMEPROC
    try o.dword(layout.stack + 8);
    try o.zeros(18);
    try o.dword(0x28000); // 局部变量和形参都用 RBP
    try end_record(&o, frame);
    var scopes = Scopes.init(layout.blocks, layout.size()) catch return error.invalid_object;
    for (f.locals, 0..) |v, i| {
        while (scopes.next(v.scope) catch return error.invalid_object) |event| {
            switch (event) {
                .enter => |block| {
                    const at = try record(&o, 0x1103); // S_BLOCK32
                    try o.zeros(8); // 链接器填写父记录和结束记录的偏移
                    try o.dword((block.end - block.begin) as u32);
                    try location(&o, rel, sym, block.begin as u32);
                    try o.byte(0);
                    try end_record(&o, at);
                },
                .leave => try end_scope(&o),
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
    while (scopes.next(null) catch return error.invalid_object) |_| try end_scope(&o);
    try end_scope(&o);
    try finish(&o, scope);

    const lines = try subsection(&o, 0xf2);
    try location(&o, rel, sym, 0);
    try o.word(0);
    try o.dword(layout.size());
    try o.dword(0); // 文件校验表中的偏移
    const count = (f.lines.len as u32) + 1;
    try o.dword(count);
    try o.dword(12 + count * 8);
    try o.dword(0);
    try o.dword(f.line | 0x80000000);
    for (f.lines) |row| {
        try o.dword(layout.body_at + row.offset);
        try o.dword(row.line | 0x80000000);
    }
    try finish(&o, lines);
    const checksum = try subsection(&o, 0xf4);
    try o.dword(1); // 字符串表中的源文件名
    try o.dword(0); // 无校验和
    try finish(&o, checksum);
    const strings = try subsection(&o, 0xf3);
    try o.byte(0);
    try o.z(f.source);
    try finish(&o, strings);
    return o.data();
}
