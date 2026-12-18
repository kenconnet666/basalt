// 给 C 调的转接函数（export 的名字、*fn 取地址：同 llvm/cabi.c_thunk）：一个 BIR 函数“收参数、调 名字.impl、返回”，
// 编的时候入口按 C 的约定收参数（cconv 的分类：寄存器里的几段、栈上的一格、Win64 按地址传的副本、SysV 按值压栈的整块），
// 返回按 C 的约定放（rax / rdx、xmm0 / xmm1，或者写进调用方给的地址、rax 是这个地址）——正好是 ccall.bsl 的 C 调用反过来。
// 收不了的签名（成对的可选值、错误联合这些 C 里写不出的）返回 error.unsupported，照旧由 LLVM 那边的 cabi.c_thunk 建
import std.core.mem;
import basalt.bir.ir;
import basalt.front.hir;
import basalt.front.checker.{Span};
import basalt.abi.cconv;
import .encode.{Asm, Mem, Xmm};
import .object.{Line, Var};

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
    env.module.add(name, global, &s.a, s.prologue, s.epilogue, .{ .file = decl.file, .line = decl.line, .rows = s.rows.items() });
    if (global) env.module.pin_last(); // export 的名字：不管 roots 怎么定都是全局的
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
