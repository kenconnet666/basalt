// 给 C 调的转接函数（export 的名字、*fn 取地址：同 llvm/cabi.c_thunk）：一个 BIR 函数“收参数、调 名字.impl、返回”，
// 编的时候入口按 C 的约定收参数（cconv 的分类：寄存器里的几段、栈上的一格、Win64 按地址传的副本、SysV 按值压栈的整块），
// 返回按 C 的约定放（rax / rdx、xmm0 / xmm1，或者写进调用方给的地址、rax 是这个地址）——正好是 ccall.bsl 的 C 调用反过来。
// 收不了的签名（成对的可选值、错误联合这些 C 里写不出的）返回 error.unsupported，照旧由 LLVM 那边的 cabi.c_thunk 建
// 还有程序的入口：C 的 main（c_main）
import std.core.mem;
import basalt.bir.ir;
import basalt.front.hir;
import basalt.front.checker.{Span};
import basalt.front.types.{Type};
import basalt.abi.cconv;
import .encode.{Asm, Mem, Reg, Xmm};
import basalt.mc.object.{Line, Var};
import .unwind;
import basalt.mc.env.{Env, Where};
import basalt.mc.data.{Cx, TestRow, error_cstrings, test_table};

// 转接函数编进 env.module，符号名 name（export 的名字，或者 *fn 用的 名字.cfn）
pub fn c_thunk(arena: *mem.Arena, env0: Env, f: *hir.Function, name: []const u8, global: bool, why: *[]const u8) !void {
    const sig = cconv.classify_sig(&env0.cconv, f.ty.!, false) ?? {
        why.* = "C signature";
        return error.unsupported;
    };
    var env = env0;
    env.debug = false; // 转接函数没有自己的变量，调试器照样能按 .pdata / .eh_frame 走过去
    var g = thunk_body(arena.allocator(), f);
    const order = [_]ir.Id{0};
    var s = Sel{ .arena, .env, .f = &g, .src = f, .a = Asm.init(arena), .why, .rows = arena.list(Line), .homes = arena.map(*hir.Local, i32), .vars = arena.list(Var), .var_locals = arena.list(?*hir.Local), .c_sig = sig };
    try s.run(f, &order);
    const decl = env.where (env.ctx, .{ .unit = f.unit, .begin = f.decl.name_span.begin, .end = f.decl.name_span.end });
    env.module.add(name, global, s.a.bytes(), s.a.relocs.items(), unwind.frame(arena.allocator(), s.prologue, s.epilogue, 0, env.windows), .{ .file = decl.file, .line = decl.line, .rows = s.rows.items() });
    if (global) env.module.pin_last(); // export 的名字：不管 roots 怎么定都是全局的
}

// C 的入口（main）的帧：push rbp；mov rbp, rsp；sub rsp, stack（16 的倍数：Windows 的影子区、栈上的参数、rbp 下面存的东西）。
// 尾声同 Sel.run：Windows 的展开器只认 add rsp, n；pop；ret
const Entry = struct {
    a: Asm,
    stack: u32,
    push_end: u8 = 0,
    frame_end: u8 = 0,
    alloc_end: u8 = 0,

    fn begin(arena: *mem.Arena, stack: u32) Entry {
        var e = Entry{ .a = Asm.init(arena), .stack };
        e.a.push(.rbp);
        e.push_end = e.a.pos() as u8;
        e.a.mov_rr(.q, .rbp, .rsp);
        e.frame_end = e.a.pos() as u8;
        e.a.alu_ri(.sub, .q, .rsp, stack as i32);
        e.alloc_end = e.a.pos() as u8;
        return e;
    }

    // 结果已经在 eax：尾声、编进模块（全局的 main），行号都记在 where 那一行
    fn end(self: *Entry, env: *const Env, where: Where) !void {
        const epilogue = self.a.pos();
        if (env.windows) {
            self.a.alu_ri(.add, .q, .rsp, self.stack as i32);
            self.a.pop(.rbp);
        } else self.a.code.push(0xC9); // leave
        const restore = self.a.pos();
        self.a.ret();
        try self.a.finish();
        const rows = [_]Line{.{ .offset = 0, .file = where.file, .line = where.line }};
        env.module.add("main", true, self.a.bytes(), self.a.relocs.items(), unwind.frame(env.module.arena.allocator(), .{ .push_end = self.push_end, .frame_end = self.frame_end, .alloc_end = self.alloc_end, .stack = self.stack, .restore }, epilogue, 0, env.windows), .{ .file = where.file, .line = where.line, .rows = &rows });
        env.module.pin_last();
    }
};

fn arg_regs(env: *const Env) []const Reg {
    return if (env.windows) &win_args else &sysv_args;
}

// C 的 main（同 emit.main_wrapper）：bs_rt_init(argc, argv)（两个参数还在 C 约定的寄存器里，原样交过去）、调 main；
// main 返回了错误时退出码是 bs_report_error(编号, 按编号的错误名) 的结果，否则 0
pub fn c_main(cx: Cx, main: *hir.Function) !void {
    const env = cx.env;
    const m = env.module;
    var e = Entry.begin(cx.arena, 32);
    const a = &e.a;
    a.call(m.symbol("bs_rt_init"));
    a.call(m.symbol(env.callee_name(env.ctx, main)));
    const done = a.label();
    if (main.ty.!.data.function.ret.data == .error_union) { // !void 的结果是 u16 的错误编号（0 是没出错），在 ax
        const arg = arg_regs(env);
        const ok = a.label();
        a.movzx(.d, .w, arg[0], .{ .reg = Reg.rax as u8 });
        a.test_rr(.d, arg[0], arg[0]);
        a.jcc(.e, ok);
        a.lea(arg[1], Mem.global(error_cstrings(cx), 0));
        a.call(m.symbol("bs_report_error"));
        a.jmp(done);
        a.bind(ok);
    }
    a.alu_rr(.xor, .d, .rax, .rax);
    a.bind(done);
    try e.end(env, env.where (env.ctx, .{ .unit = main.unit, .begin = main.decl.name_span.begin, .end = main.decl.name_span.end }));
}

// 测试构建的 C main（同 emit.test_main）：bs_rt_init(argc, argv)，再把测试表交给 bs_test_main / bs_bench_main
// （表、行数、argc、argv、按编号的错误名），它的结果就是退出码。argc、argv 先存在 rbp 下面（调 bs_rt_init 会冲掉参数寄存器）
pub fn c_test_main(cx: Cx, rows: []const TestRow, bench: bool, where: Where) !void {
    const env = cx.env;
    const m = env.module;
    const arg = arg_regs(env);
    var e = Entry.begin(cx.arena, 64); // 影子区 32、Windows 的第 5 个参数 8、存的 argc / argv 16
    const a = &e.a;
    const argc = Mem.at(.rbp, -8);
    const argv = Mem.at(.rbp, -16);
    a.store(.q, argc, arg[0]);
    a.store(.q, argv, arg[1]);
    a.call(m.symbol("bs_rt_init"));
    const names = Mem.global(error_cstrings(cx), 0);
    if (env.windows) {
        a.lea(.rax, names);
        a.store(.q, Mem.at(.rsp, 32), .rax);
    } else a.lea(arg[4], names);
    a.lea(arg[0], Mem.global(test_table(cx, rows), 0));
    a.mov_ri(.d, arg[1], rows.len as i64);
    a.load(.d, arg[2], argc);
    a.load(.q, arg[3], argv);
    a.call(m.symbol(if (bench) "bs_bench_main" else "bs_test_main"));
    try e.end(env, where);
}

// *fn 取 f 的地址要不要转接函数（同 llvm/cabi.needs_thunk）：C 的函数、裸函数不要；每个参数和返回值两边都是一个格、
// C 那边直接传（不拆、不按地址、返回的不用扩展）且类型一样的不要——经 *fn 的 #tail 一路尾调用下去要这样
pub fn needs_thunk(arena: *mem.Arena, env: Env, f: *hir.Function, sig: *Type) bool {
    if (f.is_extern or f.naked) return false;
    const c = cconv.classify_sig(&env.cconv, sig, false) ?? return false;
    const ft = sig.data.function;
    var why: []const u8 = "";
    var g = ir.Function{ .a = arena.allocator(), .name = "", .args = &.{}, .ret = ft.ret };
    var s = Sel{ .arena, .env, .f = &g, .src = f, .a = Asm.init(arena), .why = &why, .rows = arena.list(Line), .homes = arena.map(*hir.Local, i32), .vars = arena.list(Var), .var_locals = arena.list(?*hir.Local) };
    if (!same_cell(&s, c.ret, ft.ret, true)) return true;
    for p, i in ft.params, [0..) {
        if (!same_cell(&s, c.args[i], p, false)) return true;
    }
    return false;
}

fn same_cell(s: *Sel, a: cconv.Arg, t: *Type, ret: bool) bool {
    if (t.data == .void_ or t.data == .noreturn) return ret and a.kind == .ignore;
    if (a.flatten or a.pad != null or a.inreg) return false;
    if (a.kind != .direct and (ret or a.kind != .extend)) return false;
    if (ret and (a.sext or a.zext)) return false;
    const k = s.kind_of(t) catch return false;
    const part = switch (a.coerce ?? return false) {
        .one => |p| p,
        else => return false,
    };
    const pointer = t.data == .pointer or (t.data == .optional and t.data.optional.data == .pointer);
    return switch (part) {
        .value => |v| v == t and (k == .int or k == .float),
        .scalar => |sc| switch (sc) {
            .ptr => pointer,
            .int => |bits| !pointer and k == .int and k.int.bits == bits,
            .float => |fk| k == .float and t.data == .float and t.data.float == fk,
        },
        else => false,
    };
}

// 转接函数的 BIR：参数照原样交给 f（basalt 之间的约定；f 是 export 的，调的是 名字.impl），返回它的结果
fn thunk_body(a: mem.Allocator, f: *hir.Function) ir.Function {
    const ft = f.ty.!.data.function;
    var g = ir.Function{ .a, .name = f.symbol, .args = ft.params, .ret = ft.ret };
    const bb = g.block();
    const span = Span{};
    const args = mem.alloc(a, ir.Id, ft.params.len);
    for p, i in ft.params, [0..) { args[i] = g.put(bb, p, span, .param); }
    const call = g.put(bb, ft.ret, span, .{ .call = .{ .target = .{ .direct = f }, .sig = f.ty.!, .args } });
    const end: ir.Term = if (ft.ret.data == .noreturn) .unreachable_ else if (ft.ret.data == .void_) .ret_void else .{ .ret = call };
    g.finish(bb, span, end);
    return g;
}

// 第二步要拷的整块：Win64 按地址传进来的副本（地址存在临时区的第 temp 格）、SysV 按值压在调用方栈上的（第 stack 格起）
const Block = struct { id: ir.Id, size: u32, temp: ?u32 = null, stack: u32 = 0 };

// 按 C 的约定收参数，放进第一个块的参数（同 cabi.c_thunk 的 c_store）：寄存器里的先放（不调函数），整块的最后拷（大的调 memcpy 会冲掉参数寄存器）
pub fn receive_c(self: *Sel, entry: *const ir.Block, sig: cconv.Sig) !void {
    var cur = ArgCursor{ .windows = self.env.windows };
    if (sig.ret.kind == .indirect) { // 结果写进调用方给的地址：第一个参数
        self.receive_raw(&cur, .rax);
        self.a.store(.q, self.frame_at(self.sret_slot), .rax);
    }
    var blocks = self.arena.list(Block);
    var temps: u32 = 0;
    var parts = self.arena.list(CPart);
    for id, i in entry.params.items, [0..) {
        const a = sig.args[i];
        switch (a.kind) {
            .ignore => {},
            .indirect => {
                const size = self.size_of(self.f.values.items[id].ty);
                if (a.byval) {
                    blocks.push(.{ .id, .size, .stack = cur.block(size, #max(a.align, 8)) });
                } else {
                    self.receive_raw(&cur, .rax);
                    self.a.store(.q, self.frame_at(self.temp + (temps * 8) as i32), .rax);
                    blocks.push(.{ .id, .size, .temp = temps });
                    temps += 1;
                }
            },
            .direct, .extend => {
                const dst = try c_image(self, id);
                parts.clear();
                try c_parts(self, a, &parts);
                for p in parts.items() {
                    const at = self.at(dst, p.off);
                    if (p.float) |d| {
                        switch (cur.next_float()) {
                            .xmm => |x| {
                                if (p.half) {
                                    self.a.xmm_to_gpr(.d, .rax, x);
                                    self.a.store(.w, at, .rax);
                                } else if (p.vec) {
                                    self.a.movdqu_store(at, x);
                                } else self.a.fstore(d, at, x);
                            },
                            .stack => |k| {
                                if (p.vec) return self.no("16-byte C argument on the stack"); // 栈上要按 16 对齐、占两格
                                self.a.load(.q, .rax, self.incoming(k));
                                store_bytes(self, at, .rax, p.size);
                            },
                            .reg => return self.no("C float argument in an integer register"),
                        }
                    } else {
                        switch (cur.next()) {
                            .reg => |r| {
                                self.a.mov_rr(.q, .rax, r);
                                store_bytes(self, at, .rax, p.size);
                            },
                            .stack => |k| {
                                self.a.load(.q, .rax, self.incoming(k));
                                store_bytes(self, at, .rax, p.size);
                            },
                            .xmm => return self.no("C integer argument in an xmm register"),
                        }
                    }
                }
            },
        }
    }
    for b in blocks.items() {
        var src = self.incoming(b.stack);
        if (b.temp) |t| {
            self.a.load(.q, .r11, self.frame_at(self.temp + (t * 8) as i32));
            src = Mem.at(.r11, 0);
        }
        self.copy_bytes(try c_image(self, b.id), src, b.size);
    }
    for id in entry.params.items { c_normalize(self, id); } // 整数按自己的类型扩、聚合的规整
}

// 按 C 的约定返回 v（同 cabi.c_thunk 的 c_load）
pub fn return_c(self: *Sel, v: ir.Id, sig: cconv.Sig) !void {
    switch (sig.ret.kind) {
        .ignore => {},
        .indirect => {
            self.a.load(.q, .r11, self.frame_at(self.sret_slot));
            self.copy_bytes(Mem.at(.r11, 0), try c_image(self, v), self.size_of(self.f.values.items[v].ty));
            self.a.load(.q, .rax, self.frame_at(self.sret_slot));
        },
        .direct, .extend => {
            if (self.kinds[v] == .int) { // 一个格的整数：整格已经按自己的符号扩好（extend 的 C 也要这样）
                self.get(.rax, v);
                return;
            }
            const src = try c_image(self, v);
            var parts = self.arena.list(CPart);
            try c_parts(self, sig.ret, &parts);
            var ints: u32 = 0;
            var sse: u32 = 0;
            for p in parts.items() {
                if (p.float) |d| {
                    if (sse == 2) return self.no("C result in more than two xmm registers");
                    const x: Xmm = if (sse == 0) .xmm0 else .xmm1;
                    if (p.half) {
                        self.a.movzx(.d, .w, .rax, .{ .mem = self.at(src, p.off) });
                        self.a.gpr_to_xmm(.d, x, .rax);
                    } else if (p.vec) {
                        self.a.movdqu_load(x, self.at(src, p.off));
                    } else self.a.fload(d, x, self.at(src, p.off));
                    sse += 1;
                } else {
                    if (ints == 2) return self.no("C result in more than two registers");
                    load_bytes(self, if (ints == 0) .rax else .rdx, self.at(src, p.off), p.size);
                    ints += 1;
                }
            }
        },
    }
}
