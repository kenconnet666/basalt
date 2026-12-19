// x86-64 的后端接进 basalt.mc 的口（mc/backend.bsl 的 Backend）：选指令（select.bsl）、@naked 的汇编（assembler.bsl）、
// 给 C 调的转接函数和入口（centry.bsl）
import std.core.mem;
import std.core.fmt;
import basalt.bir.ir;
import basalt.front.hir;
import basalt.front.types.{Type};
import basalt.mc.backend.{Backend};
import basalt.mc.env.{Env, Where};
import basalt.mc.data.{Cx, TestRow};
import basalt.mc.object.{DataKind, DataReloc};
import .encode.{Asm};
import .assembler;
import .unwind.{NakedUnwind};
import .unwind;
import .select;
import .centry;

pub const X64 = struct {
    pub fn function(self: *X64, arena: *mem.Arena, env: Env, f: *const ir.Function, src: *hir.Function, order: []const ir.Id, name: []const u8, global: bool, why: *[]const u8) !void {
        _ = self;
        try select.function(arena, env, f, src, order, name, global, why);
    }

    pub fn naked(self: *X64, arena: *mem.Arena, env: Env, f: *hir.Function, texts: []const []const u8, why: *[]const u8) !void {
        _ = self;
        try naked_fn(arena, env, f, texts, why);
    }

    pub fn c_thunk(self: *X64, arena: *mem.Arena, env: Env, f: *hir.Function, name: []const u8, global: bool, why: *[]const u8) !void {
        _ = self;
        try centry.c_thunk(arena, env, f, name, global, why);
    }

    pub fn needs_thunk(self: *X64, arena: *mem.Arena, env: Env, f: *hir.Function, sig: *Type) bool {
        _ = self;
        return centry.needs_thunk(arena, env, f, sig);
    }

    pub fn c_main(self: *X64, cx: Cx, main: *hir.Function) !void {
        _ = self;
        try centry.c_main(cx, main);
    }

    pub fn c_test_main(self: *X64, cx: Cx, rows: []const TestRow, bench: bool, where: Where) !void {
        _ = self;
        try centry.c_test_main(cx, rows, bench, where);
    }
};

var instance = X64{};

// 给 mc 的接口值（没有状态，各线程共用一个）
pub fn backend() Backend {
    return &instance as Backend;
}

// @naked 的函数：自己的汇编器编（assembler.bsl 的整段汇编：.seh_*、.cfi_undefined、.pushsection 这些伪指令），没有序言尾声
fn naked_fn(arena: *mem.Arena, env: Env, f: *hir.Function, texts: []const []const u8, why: *[]const u8) !void {
    const al = arena.allocator();
    const m = env.module;
    var code = Asm.init(arena);
    var whole = assembler.Whole.init(arena);
    var assembly = assembler.Assembler.init(arena, &code, |name| => m.symbol(name));
    assembly.whole = &whole;
    for text in texts {
        assembly.text(text) catch {
            why.* = assembly.reason;
            return error.unsupported;
        };
    }
    code.finish() catch {
        why.* = "naked: label";
        return error.unsupported;
    };
    const decl = env.where (env.ctx, .{ .unit = f.unit, .begin = f.decl.name_span.begin, .end = f.decl.name_span.end });
    // .pushsection 的数据块：照节名、标志定种类（.tls 开头的是线程局部的、带 w 的可写），标签定义成符号（.globl 的是全局的）
    for b, k in whole.blocks.items(), [0..) {
        const kind: DataKind = if (b.name.starts_with(".tls")) .tdata else if (b.flags.index_of_byte('w') != null) .data else if (b.addrs.len() != 0) .relro else .rodata;
        const sec = m.data_section(kind, b.name, null);
        var relocs = arena.list(DataReloc);
        for r in b.addrs.items() { relocs.push(.{ .offset = r.offset, .symbol = m.symbol(r.name) }); }
        const blk = m.define_data(fmt.alloc_print(al, $"{f.symbol}.data.{k}"), false, sec, b.bytes.items(), b.bytes.len() as u64, 8, relocs.items());
        const base = m.symbols.items()[blk].value;
        for l in b.labels.items() { _ = m.define_label(l.name, whole.globals.get(l.name) != null, sec, base + l.offset); }
    }
    var nu = NakedUnwind{ .seh = whole.seh, .prolog_end = whole.prolog_end, .cfi_undefined_rip = whole.cfi_undefined_rip, .allocs = whole.allocs.items() };
    if (whole.handler) |h| nu.handler = m.symbol(h);
    m.add_naked(f.symbol, true, code.bytes(), code.relocs.items(), unwind.naked_frame(arena.allocator(), nu, m.windows), decl.file, decl.line);
}
