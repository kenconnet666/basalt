// C 调用：按 abi 包的 cconv 分类摆实参、收返回值（SysV / Win64 的整数、浮点、按内存传的聚合）。
// 从 select.bsl 拆出来的一组 Sel 的操作：收 self: *Sel 的函数，同一个文件夹里 pub 的直接看得见

import std.core.mem;
import std.core.collections.{ArenaList};
import basalt.bir.ir;
import basalt.front.types;
import basalt.abi.cconv;
import .encode.{Reg, Mem, Xmm};

// 实参、结果在 C 里的样子：聚合是它的存储；一个格的标量是它的格（小端：低处就是值）；切片、接口、Fn 的两个格正好是 C 的 { 指针, 指针 }
pub fn c_image(self: *Sel, id: ir.Id) !Mem {
    switch (self.kinds[id]) {
        .agg => return self.storage(id),
        .int, .float => return self.synced_cell(id), // 分到寄存器的先写回槽（实参从内存读；结果写进来以后 c_normalize 再 put）
        .pair => {
            const t = self.f.values.items[id].ty;
            self.sync_pair(id); // 分到寄存器的先写回两格（C 那边从内存读；写结果的之后 c_normalize 再读回寄存器）
            if (t.data == .slice or t.data == .interface_ or t.data == .closure) return self.cell(id, 0);
            // 128 位的整数：低 64 位、高 64 位两个格挨着，正好是 C 的 __int128 在内存里的样子
            if (types.int_repr(t)) |it| if (it.data.int.bits == 128) return self.cell(id, 0);
            return self.no("C value of a pair kind");
        },
        else => return self.no("C value kind"),
    }
}

// 一个参数 / 返回值按 cabi 的分类拆成的几段（direct / extend 的；拆开传的记录一段一段的，别的就一段）
pub fn c_parts(self: *Sel, a: cconv.Arg, out: *ArenaList(CPart)) !void {
    if (a.pad != null) return self.no("C argument padding");
    const c = a.coerce ?? return self.no("C argument without a type");
    switch (c) {
        .one => |p| {
            if (p == .scalar and p.scalar == .int and p.scalar.int == 128) { // __int128（SysV）：低 64 位、高 64 位两个整数寄存器
                out.push(.{ .off = 0, .size = 8, .align = 8 });
                out.push(.{ .off = 8, .size = 8, .align = 8 });
                return;
            }
            if (p == .vector and p.vector.len == 2 and p.vector.elem == .int and p.vector.elem.int == 64) { // Win64 返回的 i128：xmm0 的 16 个字节
                out.push(.{ .off = 0, .size = 16, .align = 16, .float = true, .vec = true });
                return;
            }
            out.push(try c_part(self, p, 0));
        },
        .record => |r| {
            if (r.packed) return self.no("packed C record");
            var off: u32 = 0;
            for p in r.parts {
                if (cconv.is_padding(a.padded, p)) {
                    off += p.pad as u32;
                    continue;
                }
                var part = try c_part(self, p, 0);
                off = mem.align_forward(off, part.align) as u32;
                part.off = off;
                out.push(part);
                off += part.size;
            }
        },
        .array => return self.no("C array coercion"),
    }
}

pub fn c_part(self: *Sel, p: cconv.Part, off: u32) !CPart {
    switch (p) {
        .scalar => |s| switch (s) {
            .ptr => return .{ .off, .size = 8, .align = 8 },
            .int => |bits| {
                if (bits > 64) return self.no("C integer wider than 64 bits");
                const size = (bits + 7) / 8;
                var al: u32 = 1;
                while (al < size) al *= 2;
                return .{ .off, .size, .align = al };
            },
            .float => |k| return c_float(self, k, off),
        },
        .value, .mem => |t| {
            if (t.data == .float) return c_float(self, t.data.float, off);
            if (Sel.cells(try self.kind_of(t)) != 1) return self.no("C value part kind");
            const size = self.size_of(t);
            return .{ .off, .size, .align = #max(self.align_of(t), 1) };
        },
        else => return self.no("C part kind"),
    }
}

pub fn c_float(self: *Sel, k: types.FloatKind, off: u32) !CPart {
    return switch (k) {
        .f32 => .{ .off, .size = 4, .align = 4, .float = false },
        .f64 => .{ .off, .size = 8, .align = 8, .float = true },
        .f16, .bf16 => .{ .off, .size = 2, .align = 2, .float = false, .half = true }, // xmm 的低 16 位
        .f128 => .{ .off, .size = 16, .align = 16, .float = true, .vec = true }, // SysV 的 _Float128：一个 xmm 的 16 个字节（Win64 按地址传，到不了这）
        else => self.no("C float kind"), // f80：x87 的类，在栈上和 st(0) 里
    };
}

// 帧里要留的（宽松的上界）：出参区，按地址传的副本和放结果的临时区
pub fn c_needs(self: *Sel, c: ir.Call) CNeeds {
    const ft = c.sig.data.function;
    var stack: u32 = 8 * ((c.args.len as u32) + 1);
    var scratch: u32 = 0;
    for p in ft.params {
        const n = mem.align_forward(self.size_of(p), 16) as u32;
        stack += n;
        scratch += n;
    }
    if (ft.ret.data != .void_ and ft.ret.data != .noreturn) scratch += mem.align_forward(self.size_of(ft.ret), 16) as u32;
    return .{ .stack, .scratch };
}

pub fn c_call(self: *Sel, x: ir.Call, result: ?ir.Id) !void {
    const ft = x.sig.data.function;
    const l = cconv.classify_sig(&self.env.cconv, x.sig, x.variadic) ?? return self.no("C signature");
    var cur = ArgCursor{ .windows = self.env.windows };
    var items = self.arena.list(CItem);
    var scratch = self.copies; // 副本区：按地址传的参数的副本，再后面是放结果的临时区
    // 结果经 sret：聚合的直接写进它的存储，别的（切片这些）先写临时区再拷回去
    var ret_at: ?Mem = null;
    if (l.ret.kind == .indirect) {
        const r = result ?? return self.no("C result without a value");
        var dst = self.frame_at(scratch);
        if (self.kinds[r] == .agg) {
            dst = self.storage(r);
        } else {
            scratch += mem.align_forward(self.size_of(ft.ret), 16) as i32;
        }
        ret_at = dst;
        items.push(.{ .src = dst, .addr = true, .at = cur.next() });
    }
    var parts = self.arena.list(CPart);
    for arg, i in x.args, [0..) {
        if (i >= ft.params.len) { // 变参多给的：检查时按 C 的默认提升做好了，一个格的照常传（Win64 上浮点在整数寄存器里也放一份）
            const k = self.kinds[arg];
            if (k == .float) {
                const at = cur.next_float();
                const dup: ?Reg = if (self.env.windows and at == .xmm) win_args[at.xmm as usize] else null;
                items.push(.{ .src = self.synced_cell(arg), .float = k.float.double, .at, .dup });
            } else if (Sel.cells(k) == 1) {
                items.push(.{ .src = self.synced_cell(arg), .at = cur.next() });
            } else return self.no("variadic argument kind");
            continue;
        }
        const a = l.args[i];
        switch (a.kind) {
            .ignore => {},
            .indirect => {
                const size = self.size_of(ft.params[i]);
                const src = try c_image(self, arg);
                if (a.byval) { // SysV：整个按值压栈（按它的对齐，至少 8）
                    const slot = cur.block(size, #max(a.align, 8));
                    items.push(.{ .src, .at = .{ .stack = slot }, .block = size });
                } else { // Win64：调用方拷一份，传副本的地址
                    const copy = self.frame_at(scratch);
                    self.copy_bytes(copy, src, size);
                    scratch += mem.align_forward(size, 16) as i32;
                    items.push(.{ .src = copy, .addr = true, .at = cur.next() });
                }
            },
            .direct, .extend => {
                const src = try c_image(self, arg);
                const whole = self.kinds[arg] == .int; // 一个格的整数：整格读（已按自己的符号扩展到 64 位，extend 的不用再扩）
                parts.clear();
                try c_parts(self, a, &parts);
                for p in parts.items() {
                    const at = if (p.float != null) cur.next_float() else cur.next();
                    items.push(.{ .src = self.at(src, p.off), .size = if (whole) 8 else p.size, .float = p.float, .half = p.half, .vec = p.vec, .at });
                }
            },
        }
    }
    // 先放栈上的（经 rax 中转；整块的拷，大的调 memcpy），再放寄存器：参数寄存器里不放别的
    const shadow: i32 = if (self.env.windows) 32 else 0;
    for it in items.items() {
        if (it.at != .stack) continue;
        if (it.vec) return self.no("16-byte C argument on the stack"); // 栈上要按 16 对齐、占两格
        const dst = Mem.at(.rsp, shadow + (it.at.stack * 8) as i32);
        if (it.block != 0) {
            self.copy_bytes(dst, it.src, it.block);
        } else if (it.addr) {
            self.a.lea(.rax, it.src);
            self.a.store(.q, dst, .rax);
        } else {
            load_bytes(self, .rax, it.src, it.size);
            self.a.store(.q, dst, .rax);
        }
    }
    for it in items.items() {
        switch (it.at) {
            .reg => |r| if (it.addr) self.a.lea(r, it.src) else load_bytes(self, r, it.src, it.size),
            .xmm => |xr| {
                if (it.half) {
                    self.a.movzx(.d, .w, .rax, .{ .mem = it.src });
                    self.a.gpr_to_xmm(.d, xr, .rax);
                } else if (it.vec) {
                    self.a.movdqu_load(xr, it.src);
                } else self.a.fload(it.float.!, xr, it.src);
                if (it.dup) |r| self.a.load(.q, r, it.src);
            },
            .stack => {},
        }
    }
    if (x.variadic and !self.env.windows) self.a.mov_ri(.d, .rax, #min(cur.used_xmm, 8) as i64); // al：用了几个 xmm 寄存器
    switch (x.target) {
        .direct => |callee| self.a.call(self.env.module.symbol(self.env.callee_name(self.env.ctx, callee))),
        .indirect => |fp| {
            self.get(.r11, fp);
            self.a.call_r(.r11);
        },
        else => return self.no("C call target"),
    }
    const r = result ?? return;
    switch (l.ret.kind) {
        .ignore => {},
        .indirect => {
            if (self.kinds[r] == .agg) {
                canon(self, r);
            } else {
                self.copy_bytes(try c_image(self, r), ret_at.!, self.size_of(ft.ret));
                c_normalize(self, r);
            }
        },
        .direct, .extend => {
            const dst = try c_image(self, r);
            parts.clear();
            try c_parts(self, l.ret, &parts);
            var ints: u32 = 0;
            var sse: u32 = 0;
            for p in parts.items() {
                if (p.float) |d| {
                    const xr: Xmm = if (sse == 0) .xmm0 else .xmm1;
                    if (p.half) {
                        self.a.xmm_to_gpr(.d, .rax, xr);
                        self.a.store(.w, self.at(dst, p.off), .rax);
                    } else if (p.vec) {
                        self.a.movdqu_store(self.at(dst, p.off), xr);
                    } else self.a.fstore(d, self.at(dst, p.off), xr);
                    sse += 1;
                } else {
                    const src: Reg = if (ints == 0) .rax else .rdx;
                    if (self.kinds[r] == .int) self.a.store(.q, dst, src) else store_bytes(self, self.at(dst, p.off), src, p.size);
                    ints += 1;
                }
            }
            if (ints > 2 or sse > 2) return self.no("C result in more than two registers");
            c_normalize(self, r);
        },
    }
}

// C 写回来的整数：高处没有定义（返回 bool 只管 al），按值的类型规整
pub fn c_normalize(self: *Sel, id: ir.Id) void {
    switch (self.kinds[id]) {
        .int => |k| {
            self.a.load(.q, .rax, self.cell(id, 0));
            self.extend(.rax, k.bits, k.signed);
            self.put(id, .rax);
        },
        .agg => canon(self, id),
        .float => if (self.xreg_of(id)) |x| self.a.fload(true, x, self.cell(id, 0)), // 分到 xmm 的从刚写好的那格读回去
        .pair => for i in [0..2) { // 分到寄存器的从刚写好的两格读回去
            if (self.cell_reg(id, i as u32)) |r| self.a.load(.q, r, self.cell(id, i as u32));
        },
        else => {},
    }
}

// 从 m 读 size 个字节（零扩展）进 r：1、2、4、8 一条指令，别的从高到低一个字节一个字节拼（经 r11）
pub fn load_bytes(self: *Sel, r: Reg, m: Mem, size: u32) void {
    switch (size) {
        1 => self.a.movzx(.d, .b, r, .{ .mem = m }),
        2 => self.a.movzx(.d, .w, r, .{ .mem = m }),
        4 => self.a.load(.d, r, m),
        8 => self.a.load(.q, r, m),
        else => {
            self.a.alu_rr(.xor, .d, r, r);
            var i = size;
            while (i > 0) {
                i -= 1;
                self.a.shift_ri(.shl, .q, r, 8);
                self.a.movzx(.d, .b, .r11, .{ .mem = self.at(m, i) });
                self.a.alu_rr(.or_, .q, r, .r11);
            }
        },
    }
}

// r 的低 size 个字节写到 m（r 会被改掉）
pub fn store_bytes(self: *Sel, m: Mem, r: Reg, size: u32) void {
    switch (size) {
        1 => self.a.store(.b, m, r),
        2 => self.a.store(.w, m, r),
        4 => self.a.store(.d, m, r),
        8 => self.a.store(.q, m, r),
        else => for i in [0..size) {
            self.a.store(.b, self.at(m, i as u32), r);
            self.a.shift_ri(.shr, .q, r, 8);
        },
    }
}

// 调的是不是按 C 的约定（extern 的函数、函数指针）
pub fn c_target(x: ir.Call) bool {
    return switch (x.target) {
        .direct => |callee| callee.is_extern,
        .indirect => true,
        else => false,
    };
}
