// CodeView C13 写出。首版函数有一个 i32 形参和 i32 返回值，局部变量相对 rbp。
// 使用 S_GPROC32 直接引用 TPI 中的 LF_PROCEDURE，由 lld 合并到最终 PDB。
import std.core.mem;
import .x64.{Bytes, Error, Function, prologue, epilogue, allocation};

const int32: u32 = 0x74;

pub fn types(arena: *mem.Arena) Error![]const u8 {
    var o = Bytes.init(arena);
    try o.dword(4);
    try o.word(10);
    try o.word(0x1201); // LF_ARGLIST 0x1000
    try o.dword(1);
    try o.dword(int32);
    try o.word(14);
    try o.word(0x1008); // LF_PROCEDURE 0x1001
    try o.dword(int32);
    try o.word(0); // C 调用约定，无附加标志
    try o.word(1);
    try o.dword(0x1000);
    return o.data();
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

pub fn symbols(arena: *mem.Arena, f: *const Function, sym: u32, rel: *Bytes) Error![]const u8 {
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
    try o.dword(f.size());
    try o.dword(prologue);
    try o.dword(f.size() - epilogue);
    try o.dword(0x1001);
    try location(&o, rel, sym, 0);
    try o.byte(1); // 有帧指针
    try o.z(f.name);
    try end_record(&o, proc);

    const frame = try record(&o, 0x1012); // S_FRAMEPROC
    try o.dword((allocation(true) as u32) + 8);
    try o.zeros(18);
    try o.dword(0x28000); // 局部变量和形参都用 RBP
    try end_record(&o, frame);
    for (f.locals) |v| {
        const local = try record(&o, 0x113e);
        try o.dword(int32);
        try o.word(if (v.param) 1 else 0);
        try o.z(v.name);
        try end_record(&o, local);
        const range = try record(&o, 0x1142); // S_DEFRANGE_FRAMEPOINTER_REL
        try o.dword(#bit_cast(u32, -(v.slot as i32)));
        try location(&o, rel, sym, prologue + v.start);
        try o.word((f.size() - epilogue - prologue - v.start) as u16);
        try end_record(&o, range);
    }
    try o.word(2);
    try o.word(6); // S_END
    try finish(&o, scope);

    const lines = try subsection(&o, 0xf2);
    try location(&o, rel, sym, 0);
    try o.word(0);
    try o.dword(f.size());
    try o.dword(0); // 文件校验表中的偏移
    const count = f.lines.len as u32;
    try o.dword(count);
    try o.dword(12 + count * 8);
    for (f.lines, 0..) |row, i| {
        try o.dword(if (i == 0) 0 else prologue + row.offset);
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
