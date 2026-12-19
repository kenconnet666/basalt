// 常量折叠（release 档，自己的后端在内联以后、跳转穿透以前做）：两边都是常量的整数、bool 运算和比较、一元运算、
// 不查的类型转换算出来（按结果的位宽回绕，同 release 档的机器码）；x | 0、x << 0、x + 0、x * 1 这类换成 x。
// 内联进来的按字节拼的读（mem.read 的展开：移位量是 i * 8）、编译期就知道的平台判断（builtin.os == .windows）
// 折完以后，跳转穿透直接跳过去、选指令把按字节拼的读并成一条。刚搭好的结构体、数组（record、array）取字段、常量下标的元素换成那个值；
// 两边移位拼成的循环移位换成 #rotr。
// 不折的：查溢出的（结果是 ?T）、除法和取余、饱和、幂、移位量超过位宽的、向量。换成 x 的用 remap.compact 换号
import std.core.mem;
import basalt.front.hir;
import basalt.front.types.{Type};
import .ir;
import .ir.{Id};
import .remap;

const rounds = 4; // 折出来的常量让别的也能折：至多再走这么多遍

// 改了给 true
pub fn run(f: *ir.Function) bool {
    const a = f.a;
    const n = f.values.items.len;
    const alias = mem.alloc(a, Id, n);
    for *x, i in alias, [0..) { x.* = i; }
    var fd = Fold{ .f = f, .alias = alias };
    var changed = false;
    var aliased = false;
    var round: u32 = 0;
    while (round < rounds) : (round += 1) {
        var any = false;
        for blk in f.blocks.items {
            for id in blk.body.items {
                if (alias[id] != id) continue;
                switch (fd.value(id)) {
                    .none => {},
                    .changed => any = true,
                    .alias => {
                        any = true;
                        aliased = true;
                    },
                }
            }
        }
        if (!any) break;
        changed = true;
    }
    if (aliased) {
        for *blk in f.blocks.items { // 换成别的值的从块里拿掉（用到它的由 compact 换成 alias）
            var k: usize = 0;
            for x in blk.body.items {
                if (alias[x] != x) continue;
                blk.body.items[k] = x;
                k += 1;
            }
            blk.body.items = blk.body.items[0..k];
        }
        remap.compact(f, alias);
    }
    return changed;
}

const Outcome = enum { none, changed, alias };

const Fold = struct {
    f: *ir.Function,
    alias: []Id,

    // x 真正是哪个值：顺着换掉的、bind（调试器看的变量位置，值就是它绑的）往下找
    fn real(self: *const Fold, x: Id) Id {
        var y = x;
        while (true) {
            if (self.alias[y] != y) {
                y = self.alias[y];
            } else if (self.f.values.items[y].op is .bind b) {
                y = b.value;
            } else return y;
        }
    }

    fn int(self: *const Fold, x: Id) ?i512 {
        const op = self.f.values.items[self.real(x)].op;
        return if (op is .int v) v else null;
    }

    fn boolean(self: *const Fold, x: Id) ?bool {
        const op = self.f.values.items[self.real(x)].op;
        return if (op is .bool_ v) v else null;
    }

    fn set(self: *Fold, id: Id, op: ir.Op) Outcome {
        self.f.values.items[id].op = op;
        return .changed;
    }

    fn same(self: *Fold, id: Id, x: Id) Outcome {
        const r = self.real(x);
        if (self.f.values.items[r].ty != self.f.values.items[id].ty) return .none; // 类型不一样（换个名字的）不换
        self.alias[id] = r;
        return .alias;
    }

    fn value(self: *Fold, id: Id) Outcome {
        const v = &self.f.values.items[id];
        switch (v.op) {
            .binary => |b| return self.binary(id, v.ty, b),
            .cmp => |c| {
                if (self.int(c.lhs)) |x| if (self.int(c.rhs)) |y| return self.set(id, .{ .bool_ = compare(c.op, x, y) });
                if (self.boolean(c.lhs)) |x| if (self.boolean(c.rhs)) |y| if (c.op == .eq or c.op == .ne) return self.set(id, .{ .bool_ = (x == y) == (c.op == .eq) });
                return .none;
            },
            .unary => |u| {
                if (u.op == .not) if (self.boolean(u.operand)) |x| return self.set(id, .{ .bool_ = !x });
                const k = int_type(v.ty) ?? return .none;
                const x = self.int(u.operand) ?? return .none;
                return switch (u.op) {
                    .neg_wrap => self.set(id, .{ .int = wrap(-%x, k) }),
                    .bnot => self.set(id, .{ .int = wrap(~x, k) }),
                    else => .none, // neg 在 release 档不查也是回绕，但留给选指令（少见）
                };
            },
            .field => |x| { // 刚搭好的结构体取字段：就是那个字段的值（内联进来的结构体实参、scalarize 拼回来的……）
                const base = self.f.values.items[self.real(x.base)].op;
                if (base is .record fs) if (x.index < fs.len) return self.same(id, fs[x.index]);
                return .none;
            },
            .array_item => |x| { // 刚搭好的数组、向量取常量下标的元素（scalarize 拆向量运算时先拼再取）
                const base = self.f.values.items[self.real(x.base)].op;
                if (base is .array items) if (self.int(x.index)) |k| if (k >= 0 and k < (items.len as i512)) return self.same(id, items[k as usize]);
                return .none;
            },
            .resize => |r| {
                const k = int_type(v.ty) ?? return .none;
                const x = self.int(r.value) ?? return .none;
                if (r.checked and wrap(x, k) != x) return .none; // 带检查的：装得下才折（装不下的留给 debug 档在运行时报）
                return self.set(id, .{ .int = wrap(x, k) });
            },
            else => return .none,
        }
    }

    fn binary(self: *Fold, id: Id, ty: *Type, b: ir.Binary) Outcome {
        if (b.checked) return .none;
        if (ty.data == .bool_) {
            const x = self.boolean(b.lhs) ?? return .none;
            const y = self.boolean(b.rhs) ?? return .none;
            return switch (b.op) {
                .band => self.set(id, .{ .bool_ = x and y }),
                .bor => self.set(id, .{ .bool_ = x or y }),
                .bxor => self.set(id, .{ .bool_ = x != y }),
                else => .none,
            };
        }
        const k = int_type(ty) ?? return .none;
        const lc = self.int(b.lhs);
        const rc = self.int(b.rhs);
        if (lc) |x| if (rc) |y| {
            const r: i512 = switch (b.op) {
                .add, .add_wrap => x +% y,
                .sub, .sub_wrap => x -% y,
                .mul, .mul_wrap => x *% y,
                .band => x & y,
                .bor => x | y,
                .bxor => x ^ y,
                .shl => {
                    if (y < 0 or y >= (k.bits as i512)) return .none;
                    return self.set(id, .{ .int = wrap(x << (y as u9), k) });
                },
                .shr => {
                    if (y < 0 or y >= (k.bits as i512)) return .none;
                    return self.set(id, .{ .int = wrap(x >> (y as u9), k) }); // x 已按类型的符号：算术右移对有符号、无符号的非负都对
                },
                else => return .none,
            };
            return self.set(id, .{ .int = wrap(r, k) });
        };
        // 一边是单位元：换成另一边
        if (rc) |y| switch (b.op) {
            .add, .add_wrap, .sub, .sub_wrap, .bor, .bxor, .shl, .shr => if (y == 0) return self.same(id, b.lhs),
            .mul, .mul_wrap => if (y == 1) return self.same(id, b.lhs),
            else => {},
        };
        if (lc) |x| switch (b.op) {
            .add, .add_wrap, .bor, .bxor => if (x == 0) return self.same(id, b.rhs),
            .mul, .mul_wrap => if (x == 1) return self.same(id, b.rhs),
            else => {},
        };
        if (b.op == .bor or b.op == .bxor or b.op == .add_wrap) return self.rotate(id, k, b);
        return .none;
    }

    // (x >> c) | (x << (位数 - c))（两边换过来、| 换成 ^ 或者 +% 也一样：两半不重叠）是循环右移 c 位：换成 #rotr(x, c)，
    // 选指令一条 ror（同 LLVM 的 instcombine 认 funnel shift）。只认 8、16、32、64 位的无符号，移位量都是常量
    fn rotate(self: *Fold, id: Id, k: IntKind, b: ir.Binary) Outcome {
        if (k.signed or (k.bits != 8 and k.bits != 16 and k.bits != 32 and k.bits != 64)) return .none;
        const l = self.f.values.items[self.real(b.lhs)].op;
        const r = self.f.values.items[self.real(b.rhs)].op;
        const lb = if (l is .binary x) x else return .none;
        const rb = if (r is .binary x) x else return .none;
        if (lb.checked or rb.checked) return .none;
        const right = if (lb.op == .shr and rb.op == .shl) lb else if (lb.op == .shl and rb.op == .shr) rb else return .none;
        const left = if (lb.op == .shl) lb else rb;
        if (self.real(right.lhs) != self.real(left.lhs)) return .none;
        const c1 = self.int(right.rhs) ?? return .none;
        const c2 = self.int(left.rhs) ?? return .none;
        if (c1 <= 0 or c1 >= (k.bits as i512) or c1 + c2 != (k.bits as i512)) return .none;
        const args = mem.alloc(self.f.a, Id, 2);
        args[0] = self.real(right.lhs);
        args[1] = self.real(right.rhs);
        return self.set(id, .{ .numeric = .{ .op = .rotr, .args = args } });
    }
};

const IntKind = struct { bits: u32, signed: bool };

// 整数（和按整数存的枚举不算：枚举的运算不走这里）的位宽、符号；别的类型是 null
fn int_type(t: *Type) ?IntKind {
    return switch (t.data) {
        .int => |i| if (i.bits == 0 or i.bits > 512) null else .{ .bits = i.bits, .signed = i.is_signed },
        else => null,
    };
}

// 截到类型的位宽（有符号的按有符号解释）：同机器码里按位宽回绕
fn wrap(v: i512, k: IntKind) i512 {
    if (k.bits >= 512) return v;
    const full = (1 as i512) << (k.bits as u9);
    var r = v & (full - 1);
    if (k.signed and r >= full >> 1) r -= full;
    return r;
}

fn compare(op: hir.CmpOp, x: i512, y: i512) bool {
    return switch (op) {
        .eq => x == y,
        .ne => x != y,
        .lt => x < y,
        .le => x <= y,
        .gt => x > y,
        .ge => x >= y,
    };
}
