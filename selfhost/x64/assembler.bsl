// AT&T 语法的 x86-64 汇编器（自己的后端的 #asm；toolchain.md 第 3 节的 ⑤）：认 GNU as / LLVM 的写法里 std 用到的那部分——
// 标签（名字；数字的局部标签 1: …，引用写 1f / 1b）、指令（b / w / l / q 后缀，没有后缀的按寄存器定宽度）、操作数（%寄存器、
// $立即数、[%段:]位移(基址, 变址, 比例)、符号(%rip)、*间接）；一行几条用 ; 分开，# 到行尾是注释。
// 整段的汇编（@naked 的函数）还认几个伪指令（Whole）：.globl、.p2align、.seh_proc / .seh_handler / .seh_stackalloc /
// .seh_endprologue / .seh_endproc（Windows 的展开信息）、.cfi_undefined %rip（ELF：展开到这里停）。
// 编码都经 encode.Asm（和选指令共用，字节对着 clang 测过）；不认的指令、操作数、伪指令返回 error.unsupported，原因在 reason
//（这个函数照旧退回 LLVM）
import std.core.mem;
import std.core.fmt;
import std.core.collections.{ArenaList, ArenaMap};
import .encode.{Asm, Reg, Xmm, Mem, Cond, Width, Label, Rm};
import .object.{SehAlloc};

const Kind = enum { gpr, xmm };
const RegOp = struct { n: u8, w: Width, kind: Kind };
const Operand = union(enum) {
    reg: RegOp,
    imm: i64,
    mem: Mem,
    target: []const u8, // 跳转、调用的目标：符号或者标签
    indirect: Rm, // *%reg、*mem
};

// 整段的汇编里伪指令记下的（展开信息、导出的名字）：函数编完以后交给 Module.add_naked
pub const Whole = struct {
    globals: ArenaMap([]const u8, bool),
    seh: bool = false, // 有 .seh_proc
    handler: ?[]const u8 = null, // .seh_handler 的处理函数（@except）
    allocs: ArenaList(SehAlloc), // .seh_stackalloc：在哪（指令结束的位置）、多少
    blocks: ArenaList(Block), // .pushsection 开的数据块
    current: ?usize = null, // 正在往哪块里写（.popsection 回到代码）
    prolog_end: u32 = 0, // .seh_endprologue
    cfi_undefined_rip: bool = false,

    pub fn init(arena: *mem.Arena) Whole {
        return .{ .globals = arena.map([]const u8, bool), .allocs = arena.list(SehAlloc), .blocks = arena.list(Block) };
    }
};

// .pushsection 开的一块数据：节名、标志（"dw" 可写、"dr" 只读……）、字节、要填的地址（符号名）、里面的标签
pub const Block = struct {
    name: []const u8,
    flags: []const u8,
    bytes: ArenaList(u8),
    addrs: ArenaList(Addr),
    labels: ArenaList(Addr),
};
pub const Addr = struct { offset: u32, name: []const u8 };

pub const Assembler = struct {
    arena: *mem.Arena,
    a: *Asm,
    symbol: Fn([]const u8) u32, // 符号名 → 目标文件里的编号（Module.symbol）
    reason: []const u8 = "",
    whole: ?*Whole = null, // 整段的汇编：认上面那几个伪指令
    named: ArenaMap([]const u8, Label),
    back: [10]?Label = undefined, // 数字的局部标签：最近定义的（1b）
    fwd: [10]?Label = undefined, // 还没定义、已经引用了的（1f）

    pub fn init(arena: *mem.Arena, a: *Asm, symbol: Fn([]const u8) u32) Assembler {
        var s = Assembler{ .arena, .a, .symbol, .named = arena.map([]const u8, Label) };
        for i in [0..10) {
            s.back[i] = null;
            s.fwd[i] = null;
        }
        return s;
    }

    fn fail(self: *Assembler, what: []const u8, at: []const u8) anyerror {
        self.reason = fmt.alloc_print(self.arena.allocator(), $"asm: {what} '{at}'");
        return error.unsupported;
    }

    // 一段汇编：先认出里面定义的名字标签（往后跳的也找得到），再一条条编
    pub fn text(self: *Assembler, src: []const u8) !void {
        var pre = src.split("\n");
        while (pre.next()) |line| {
            var parts = strip_comment(line).split(";");
            while (parts.next()) |p| {
                var rest = p.trim();
                while (label_of(rest)) |l| {
                    if (!is_digits(l.name)) self.named.put(l.name, self.a.label());
                    rest = l.rest;
                }
            }
        }
        var lines = src.split("\n");
        while (lines.next()) |line| {
            var parts = strip_comment(line).split(";");
            while (parts.next()) |p| try self.statement(p.trim());
        }
    }

    fn statement(self: *Assembler, s0: []const u8) !void {
        var s = s0;
        while (label_of(s)) |l| {
            if (self.data_block()) |b| { // 数据块里的标签：记下偏移，编完由 emit 定义成符号
                b.labels.push(.{ .offset = b.bytes.len() as u32, .name = l.name });
            } else try self.define(l.name);
            s = l.rest;
        }
        if (s.len == 0) return;
        if (self.data_block() != null and s[0] != '.') return self.fail("instruction inside a data section", s);
        if (s[0] == '.') {
            const w = self.whole ?? return self.fail("unsupported directive", s);
            return self.directive(w, s);
        }
        var mn = s;
        var ops_text: []const u8 = "";
        if (first_space(s)) |i| {
            mn = s[0..i];
            ops_text = s[i..].trim();
        }
        if (try self.x87(mn, ops_text)) return; // x87 的寄存器栈（%st(i)）、fnstsw %ax
        if (mn == "rep" or mn == "repz" or mn == "repe") { // rep 加串操作：整条是固定的编码
            const full = fmt.alloc_print(self.arena.allocator(), $"rep {ops_text}");
            const bytes = fixed(full) ?? return self.fail("unsupported instruction", s);
            self.a.raw(bytes);
            return;
        }
        var ops: [3]Operand = undefined;
        var n: usize = 0;
        var it = OperandSplit{ .rest = ops_text };
        while (it.next()) |o| {
            if (n == 3) return self.fail("too many operands", s);
            ops[n] = try self.operand(o.trim());
            n += 1;
        }
        return self.instruction(mn, ops[0..n], s);
    }

    // x87：操作数是寄存器栈（%st、%st(i)）的几条，和 fnstsw %ax；认了返回 true（std/crt/libm/x87.bsl 用到的那些）
    fn x87(self: *Assembler, mn: []const u8, ops_text: []const u8) !bool {
        if (mn == "fnstsw") {
            if (ops_text != "%ax") return self.fail("fnstsw only to %ax", mn);
            self.a.raw(&.{ 0xDF, 0xE0 });
            return true;
        }
        const St = struct { op: []const u8, two: bool, b0: u8, b1: u8 }; // two：写成 %st(i), %st
        const table = [_]St{
            .{ .op = "fxch", .two = false, .b0 = 0xD9, .b1 = 0xC8 }, .{ .op = "fstp", .two = false, .b0 = 0xDD, .b1 = 0xD8 },
            .{ .op = "fld", .two = false, .b0 = 0xD9, .b1 = 0xC0 },  .{ .op = "fadd", .two = true, .b0 = 0xD8, .b1 = 0xC0 },
            .{ .op = "fsub", .two = true, .b0 = 0xD8, .b1 = 0xE0 },  .{ .op = "fmul", .two = true, .b0 = 0xD8, .b1 = 0xC8 },
            .{ .op = "fdiv", .two = true, .b0 = 0xD8, .b1 = 0xF0 }, .{ .op = "fucomip", .two = true, .b0 = 0xDF, .b1 = 0xE8 },
        };
        for e in table {
            if (e.op != mn) continue;
            var src = ops_text;
            if (e.two) { // %st(i), %st：结果在 st(0)
                const comma = src.index_of(",") ?? return self.fail("x87 operands", mn);
                if (src[comma + 1 ..].trim() != "%st" and src[comma + 1 ..].trim() != "%st(0)") return self.fail("x87 destination must be %st", mn);
                src = src[0..comma].trim();
            }
            const i = st_index(src) ?? return self.fail("x87 register", mn);
            self.a.raw(&.{ e.b0, e.b1 + i });
            return true;
        }
        if (mn == "faddp" or mn == "fmulp") { // faddp %st, %st(i)（不写操作数是 %st(1)）
            var i: u8 = 1;
            if (ops_text.len != 0) {
                const comma = ops_text.index_of(",") ?? return self.fail("x87 operands", mn);
                i = st_index(ops_text[comma + 1 ..].trim()) ?? return self.fail("x87 register", mn);
            }
            self.a.raw(&.{ 0xDE, (if (mn == "faddp") 0xC0 else 0xC8) + i });
            return true;
        }
        return false;
    }

    // 整段的汇编的伪指令（见文件开头）
    fn directive(self: *Assembler, w: *Whole, s: []const u8) !void {
        var name = s;
        var arg: []const u8 = "";
        if (first_space(s)) |i| {
            name = s[0..i];
            arg = s[i..].trim();
        }
        if (name == ".globl" or name == ".global") {
            w.globals.put(arg, true);
        } else if (name == ".pushsection") { // 节名[, "标志"]
            var sec = arg;
            var flags: []const u8 = "";
            if (arg.index_of_byte(',')) |comma| {
                sec = arg[0..comma].trim();
                flags = arg[comma + 1 ..].trim().trim_chars("\"");
            }
            w.blocks.push(.{ .name = sec, .flags, .bytes = self.arena.list(u8), .addrs = self.arena.list(Addr), .labels = self.arena.list(Addr) });
            w.current = w.blocks.len() - 1;
        } else if (name == ".popsection") {
            w.current = null;
        } else if (name == ".byte" or name == ".short" or name == ".long" or name == ".quad") {
            const b = self.data_block() ?? return self.fail("data outside a data section", s);
            const size: u32 = if (name == ".byte") 1 else if (name == ".short") 2 else if (name == ".long") 4 else 8;
            var vals = arg.split(",");
            while (vals.next()) |v0| {
                const v = v0.trim();
                if (parse_number(v)) |n| {
                    for k in [0..size) { b.bytes.push(#trunc(u8, #bit_cast(u64, n) >> ((8 * k) as u6))); }
                } else {
                    if (size != 8) return self.fail("a symbol's address is 8 bytes (.quad)", s);
                    b.addrs.push(.{ .offset = b.bytes.len() as u32, .name = v });
                    for _ in [0..8) { b.bytes.push(0); }
                }
            }
        } else if (name == ".p2align") { // 代码里补 nop，数据里补 0
            const n = parse_number(if (arg.index_of_byte(',')) |c| arg[0..c] else arg) ?? return self.fail("bad .p2align", s);
            const al: u32 = (1 as u32) << (n as u5);
            if (self.data_block()) |b| {
                while (b.bytes.len() % al != 0) b.bytes.push(0);
            } else {
                while (self.a.pos() % al != 0) self.a.raw(&.{0x90});
            }
        } else if (name == ".seh_proc") {
            w.seh = true;
        } else if (name == ".seh_handler") {
            const comma = arg.index_of_byte(',') ?? return self.fail("bad .seh_handler", s);
            if (arg[comma + 1 ..].trim() != "@except") return self.fail("only @except handlers", s);
            w.handler = arg[0..comma].trim();
        } else if (name == ".seh_stackalloc") {
            const n = parse_number(arg) ?? return self.fail("bad .seh_stackalloc", s);
            w.allocs.push(.{ .at = self.a.pos(), .size = #trunc(u32, n) });
        } else if (name == ".seh_endprologue") {
            w.prolog_end = self.a.pos();
        } else if (name == ".seh_endproc") {
            // 函数到这里为止：展开信息由 Module.add_naked 照记下的写
        } else if (name == ".cfi_undefined") {
            if (arg != "%rip") return self.fail("only .cfi_undefined %rip", s);
            w.cfi_undefined_rip = true;
        } else return self.fail("unsupported directive", s);
    }

    // 正在写的数据块（不在 .pushsection 里是 null）
    fn data_block(self: *Assembler) ?*Block {
        const w = self.whole ?? return null;
        const i = w.current ?? return null;
        return &w.blocks.items()[i];
    }

    fn define(self: *Assembler, name: []const u8) !void {
        if (is_digits(name)) {
            const d = try self.digit(name);
            const l = self.fwd[d] ?? self.a.label();
            self.fwd[d] = null;
            self.a.bind(l);
            self.back[d] = l;
            return;
        }
        self.a.bind(self.named.get(name).!);
    }

    fn digit(self: *Assembler, name: []const u8) !usize {
        if (name.len != 1) return self.fail("only one-digit local labels", name);
        return (name[0] - '0') as usize;
    }

    // 跳转的目标：1f / 1b、这段里定义的名字是标签，别的是符号
    fn label_ref(self: *Assembler, t: []const u8) !?Label {
        if (t.len == 2 and t[0] >= '0' and t[0] <= '9' and (t[1] == 'f' or t[1] == 'b')) {
            const d = (t[0] - '0') as usize;
            if (t[1] == 'b') return self.back[d] ?? return self.fail("no earlier local label", t);
            if (self.fwd[d] == null) self.fwd[d] = self.a.label();
            return self.fwd[d];
        }
        return self.named.get(t);
    }

    // ------------------------------------------------------------ 操作数

    fn operand(self: *Assembler, t: []const u8) !Operand {
        if (t.len == 0) return self.fail("empty operand", t);
        if (t[0] == '*') {
            return switch (try self.operand(t[1..].trim())) {
                .reg => |r| .{ .indirect = .{ .reg = r.n } },
                .mem => |m| .{ .indirect = .{ .mem = m } },
                else => self.fail("bad indirect operand", t),
            };
        }
        if (t[0] == '$') return .{ .imm = try self.number(t[1..].trim()) };
        if (t[0] == '%') {
            if (t.index_of_byte(':')) |colon| { // %gs:位移(基址)：段前缀加上后面的内存操作数
                const seg: u8 = if (t[1..colon] == "fs") 0x64 else if (t[1..colon] == "gs") 0x65 else return self.fail("unsupported segment", t);
                var m = try self.memory(t[colon + 1 ..].trim());
                m.seg = seg;
                return .{ .mem = m };
            }
            return .{ .reg = register(t[1..]) ?? return self.fail("unknown register", t) };
        }
        if (t.index_of_byte('(') != null) return .{ .mem = try self.memory(t) };
        if (parse_number(t)) |v| return .{ .mem = .{ .disp = #trunc(i32, v) } }; // 绝对地址
        return .{ .target = t };
    }

    // 位移(基址, 变址, 比例)；位移可以是 符号[+-数] 配 %rip
    fn memory(self: *Assembler, t: []const u8) !Mem {
        const open = t.index_of_byte('(');
        const disp_text = if (open) |o| t[0..o].trim() else t;
        var m = Mem{};
        var symbol: ?[]const u8 = null;
        if (disp_text.len != 0) {
            if (parse_number(disp_text)) |v| {
                m.disp = #trunc(i32, v);
            } else {
                var name = disp_text;
                var off: i64 = 0;
                if (last_sign(disp_text)) |k| {
                    name = disp_text[0..k].trim();
                    off = parse_number(disp_text[k..].trim()) ?? return self.fail("bad displacement", t);
                }
                symbol = name;
                m.disp = #trunc(i32, off);
            }
        }
        const o = open ?? {
            if (symbol != null) return self.fail("absolute symbol address (write sym(%rip))", t);
            return m;
        };
        const close = t.index_of_byte(')') ?? return self.fail("missing ')'", t);
        var parts = t[o + 1 .. close].split(",");
        var k: usize = 0;
        while (parts.next()) |p0| : (k += 1) {
            const p = p0.trim();
            if (k == 0) {
                if (p.len == 0) continue;
                if (p == "%rip") {
                    if (symbol) |s| m.symbol = self.symbol(s) else m.rip = true; // 0(%rip)：下一条指令的地址
                    return m;
                }
                const r = register(strip_percent(p)) ?? return self.fail("bad base register", t);
                if (r.kind != .gpr or r.w != .q) return self.fail("base must be a 64-bit register", t);
                m.base = r.n as Reg;
            } else if (k == 1) {
                const r = register(strip_percent(p)) ?? return self.fail("bad index register", t);
                if (r.kind != .gpr or r.w != .q) return self.fail("index must be a 64-bit register", t);
                m.index = r.n as Reg;
            } else {
                const sc = parse_number(p) ?? return self.fail("bad scale", t);
                if (sc != 1 and sc != 2 and sc != 4 and sc != 8) return self.fail("bad scale", t);
                m.scale = sc as u8;
            }
        }
        if (symbol != null) return self.fail("symbol with a base register (only sym(%rip))", t);
        return m;
    }

    fn number(self: *Assembler, t: []const u8) !i64 {
        return parse_number(t) ?? return self.fail("bad number", t);
    }

    // ------------------------------------------------------------ 指令

    fn instruction(self: *Assembler, mn: []const u8, ops: []const Operand, line: []const u8) !void {
        if (fixed(mn)) |bytes| {
            if (ops.len != 0) return self.fail("operands on an instruction without them", line);
            self.a.raw(bytes);
            return;
        }
        if (mn == "jmp" or mn == "jmpq") return self.branch(null, false, ops, line);
        if (mn == "call" or mn == "callq") return self.branch(null, true, ops, line);
        if (mn.len > 1 and mn[0] == 'j') {
            if (cond(mn[1..])) |c| return self.branch(c, false, ops, line);
        }
        if (mn.starts_with("set")) {
            if (cond(mn[3..])) |c| {
                if (ops.len != 1 or ops[0] != .reg or ops[0].reg.w != .b) return self.fail("setcc takes a byte register", line);
                self.a.setcc(c, ops[0].reg.n as Reg);
                return;
            }
        }
        if (mn.starts_with("cmov")) {
            var name = mn[4..];
            var w: ?Width = null;
            if (cond(name) == null and name.len > 1) { // cmovneq：去掉后缀
                w = suffix(name[name.len - 1]);
                name = name[0 .. name.len - 1];
            }
            if (cond(name)) |c| {
                const rs = try self.two_regs(ops, line);
                self.a.cmov(c, w ?? rs.dst.w, rs.dst.n as Reg, rs.src.n as Reg);
                return;
            }
        }
        if (extension(mn)) |x| { // movzbl 这些：源是窄的寄存器或内存
            if (ops.len != 2 or ops[1] != .reg) return self.fail("bad extension operands", line);
            const src: Rm = switch (ops[0]) {
                .reg => |r| .{ .reg = r.n },
                .mem => |m| .{ .mem = m },
                else => return self.fail("bad extension source", line),
            };
            if (x.signed) self.a.movsx(x.to, x.from, ops[1].reg.n as Reg, src) else self.a.movzx(x.to, x.from, ops[1].reg.n as Reg, src);
            return;
        }
        if (mn == "movd") return self.mov(.d, ops, line); // xmm 和 32 位的通用寄存器之间
        if (mn == "movups" or mn == "movaps" or mn == "movdqu" or mn == "movdqa") { // xmm 和内存之间 16 字节（切栈存 xmm6～15）
            if (ops.len != 2) return self.fail("two operands", line);
            const prefix: u8 = if (mn == "movdqu") 0xF3 else if (mn == "movdqa") 0x66 else 0;
            const lo: u8 = if (mn == "movdqu" or mn == "movdqa") 0x6F else if (mn == "movups") 0x10 else 0x28;
            const hi: u8 = if (mn == "movdqu" or mn == "movdqa") 0x7F else if (mn == "movups") 0x11 else 0x29;
            if (ops[0] == .mem and ops[1] == .reg and ops[1].reg.kind == .xmm) {
                self.a.xmm_mem(prefix, lo, ops[1].reg.n, ops[0].mem);
            } else if (ops[0] == .reg and ops[0].reg.kind == .xmm and ops[1] == .mem) {
                self.a.xmm_mem(prefix, hi, ops[0].reg.n, ops[1].mem);
            } else return self.fail("xmm move with memory", line);
            return;
        }
        if (mem_only(mn)) |op| { // 操作数只有一块内存、宽度是定的
            if (ops.len != 1 or ops[0] != .mem) return self.fail("one memory operand", line);
            switch (op) {
                .fnstcw => self.a.op_mem(&.{0xD9}, 7, ops[0].mem),
                .fldcw => self.a.op_mem(&.{0xD9}, 5, ops[0].mem),
                .fldt => self.a.op_mem(&.{0xDB}, 5, ops[0].mem), // 80 位的读、写
                .fstpt => self.a.op_mem(&.{0xDB}, 7, ops[0].mem),
                .stmxcsr => self.a.stmxcsr(ops[0].mem),
                .ldmxcsr => self.a.ldmxcsr(ops[0].mem),
            }
            return;
        }
        // 剩下的：名字 + 可有可无的宽度后缀
        var base = mn;
        var w: ?Width = null;
        if (!known(mn) and mn.len > 1) {
            if (suffix(mn[mn.len - 1])) |sw| {
                if (known(mn[0 .. mn.len - 1])) {
                    base = mn[0 .. mn.len - 1];
                    w = sw;
                }
            }
        }
        if (!known(base)) return self.fail("unsupported instruction", line);
        const width = w ?? reg_width(ops) ?? return self.fail("ambiguous operand size (add a b / w / l / q suffix)", line);
        return self.sized(base, width, ops, line);
    }

    fn sized(self: *Assembler, base: []const u8, w: Width, ops: []const Operand, line: []const u8) !void {
        if (alu(base)) |op| {
            if (ops.len != 2) return self.fail("two operands", line);
            switch (ops[1]) {
                .reg => |d| switch (ops[0]) {
                    .imm => |v| self.a.alu_ri(op, w, d.n as Reg, try self.imm32(v, line)),
                    .reg => |s| self.a.alu_rr(op, w, d.n as Reg, s.n as Reg),
                    .mem => |m| self.a.alu_rm(op, w, d.n as Reg, m),
                    else => return self.fail("bad source", line),
                },
                .mem => |m| switch (ops[0]) {
                    .imm => |v| self.a.alu_mi(op, w, m, try self.imm32(v, line)),
                    .reg => |s| self.a.alu_mr(op, w, m, s.n as Reg),
                    else => return self.fail("bad source", line),
                },
                else => return self.fail("bad destination", line),
            }
            return;
        }
        if (shift(base)) |op| {
            if (ops.len == 1) return self.shift1(op, w, ops[0], line);
            if (ops.len != 2 or ops[1] != .reg) return self.fail("shift a register", line);
            const d = ops[1].reg.n as Reg;
            switch (ops[0]) {
                .imm => |v| if (v == 1) self.a.shift_1(op, w, .{ .reg = d as u8 }) else self.a.shift_ri(op, w, d, #trunc(u8, #bit_cast(u64, v))),
                .reg => |c| {
                    if (c.n != 1 or c.w != .b) return self.fail("shift count is $imm or %cl", line);
                    self.a.shift_cl(op, w, d);
                },
                else => return self.fail("bad shift count", line),
            }
            return;
        }
        if (unary(base)) |op| {
            if (op == .imul and ops.len >= 2) {
                if (ops.len == 3) {
                    if (ops[0] != .imm or ops[1] != .reg or ops[2] != .reg) return self.fail("imul $imm, %src, %dst", line);
                    self.a.imul_rri(w, ops[2].reg.n as Reg, ops[1].reg.n as Reg, try self.imm32(ops[0].imm, line));
                    return;
                }
                const rs = try self.two_regs(ops, line);
                self.a.imul_rr(w, rs.dst.n as Reg, rs.src.n as Reg);
                return;
            }
            if (ops.len != 1) return self.fail("one operand", line);
            self.a.unary(op, w, try self.rm(ops[0], line));
            return;
        }
        if (base == "inc" or base == "dec") {
            if (ops.len != 1) return self.fail("one operand", line);
            self.a.inc_dec(base == "dec", w, try self.rm(ops[0], line));
            return;
        }
        if (base == "mov" or base == "movabs") return self.mov(w, ops, line);
        if (base == "lea") {
            if (ops.len != 2 or ops[0] != .mem or ops[1] != .reg or w != .q) return self.fail("leaq mem, %reg", line);
            self.a.lea(ops[1].reg.n as Reg, ops[0].mem);
            return;
        }
        if (base == "push" or base == "pop") { // 64 位的寄存器或者内存（pushq 8(%r10)：FF /6、popq：8F /0）、push 立即数（pushq $0）
            if (ops.len != 1 or w != .q) return self.fail("push / pop a 64-bit operand", line);
            switch (ops[0]) {
                .reg => |r| if (base == "push") self.a.push(r.n as Reg) else self.a.pop(r.n as Reg),
                .mem => |m| if (base == "push") self.a.op_mem(&.{0xFF}, 6, m) else self.a.op_mem(&.{0x8F}, 0, m),
                .imm => |v| if (base == "push") self.a.push_imm(try self.imm32(v, line)) else return self.fail("pop to an immediate", line),
                else => return self.fail("push / pop a 64-bit operand", line),
            }
            return;
        }
        if (base == "test") {
            if (ops.len != 2) return self.fail("two operands", line);
            switch (ops[0]) {
                .reg => |s| {
                    if (ops[1] != .reg) return self.fail("test %reg, %reg", line);
                    self.a.test_rr(w, ops[1].reg.n as Reg, s.n as Reg);
                },
                .imm => |v| self.a.test_ri(w, try self.rm(ops[1], line), try self.imm32(v, line)),
                else => return self.fail("bad test operands", line),
            }
            return;
        }
        if (base == "xchg") {
            if (ops.len != 2) return self.fail("two operands", line);
            if (ops[0] == .reg and ops[1] == .mem) {
                self.a.xchg(w, ops[1].mem, ops[0].reg.n as Reg);
            } else if (ops[0] == .mem and ops[1] == .reg) {
                self.a.xchg(w, ops[0].mem, ops[1].reg.n as Reg);
            } else return self.fail("xchg with memory", line);
            return;
        }
        if (base == "bswap") {
            if (ops.len != 1 or ops[0] != .reg) return self.fail("bswap %reg", line);
            self.a.bswap(w, ops[0].reg.n as Reg);
            return;
        }
        if (base == "bsf" or base == "bsr") {
            const rs = try self.two_regs(ops, line);
            if (base == "bsf") self.a.bsf(w, rs.dst.n as Reg, rs.src.n as Reg) else self.a.bsr(w, rs.dst.n as Reg, rs.src.n as Reg);
            return;
        }
        return self.fail("unsupported instruction", line);
    }

    fn mov(self: *Assembler, w: Width, ops: []const Operand, line: []const u8) !void {
        if (ops.len != 2) return self.fail("two operands", line);
        const src = ops[0];
        const dst = ops[1];
        if (src == .reg and dst == .reg and (src.reg.kind == .xmm or dst.reg.kind == .xmm)) { // movq / movd 在 xmm 和通用寄存器之间
            if (src.reg.kind == .xmm and dst.reg.kind == .gpr) {
                self.a.xmm_to_gpr(dst.reg.w, dst.reg.n as Reg, src.reg.n as Xmm);
            } else if (src.reg.kind == .gpr and dst.reg.kind == .xmm) {
                self.a.gpr_to_xmm(src.reg.w, dst.reg.n as Xmm, src.reg.n as Reg);
            } else return self.fail("unsupported xmm move", line);
            return;
        }
        switch (dst) {
            .reg => |d| switch (src) {
                .imm => |v| self.a.mov_ri(w, d.n as Reg, v),
                .reg => |s| self.a.mov_rr(w, d.n as Reg, s.n as Reg),
                .mem => |m| self.a.load(w, d.n as Reg, m),
                else => return self.fail("bad source", line),
            },
            .mem => |m| switch (src) {
                .imm => |v| self.a.store_imm(w, m, try self.imm32(v, line)),
                .reg => |s| self.a.store(w, m, s.n as Reg),
                else => return self.fail("bad source", line),
            },
            else => return self.fail("bad destination", line),
        }
    }

    fn shift1(self: *Assembler, op: Asm.Shift, w: Width, o: Operand, line: []const u8) !void {
        self.a.shift_1(op, w, try self.rm(o, line));
    }

    fn branch(self: *Assembler, c: ?Cond, call: bool, ops: []const Operand, line: []const u8) !void {
        if (ops.len != 1) return self.fail("one target", line);
        switch (ops[0]) {
            .target => |t| {
                if (try self.label_ref(t)) |l| {
                    if (call) return self.fail("call to a label", line);
                    if (c) |cc| self.a.jcc(cc, l) else self.a.jmp(l);
                    return;
                }
                if (c != null) return self.fail("conditional jump to a symbol", line);
                if (call) self.a.call(self.symbol(t)) else self.a.jmp_symbol(self.symbol(t));
            },
            .indirect => |r| {
                if (c != null) return self.fail("conditional indirect jump", line);
                switch (r) {
                    .reg => |n| if (call) self.a.call_r(n as Reg) else self.a.jmp_r(n as Reg),
                    .mem => |m| self.a.op_mem(&.{0xFF}, if (call) 2 else 4, m),
                }
            },
            else => return self.fail("bad branch target", line),
        }
    }

    fn two_regs(self: *Assembler, ops: []const Operand, line: []const u8) !TwoRegs {
        if (ops.len != 2 or ops[0] != .reg or ops[1] != .reg) return self.fail("two registers", line);
        return .{ .src = ops[0].reg, .dst = ops[1].reg };
    }

    fn rm(self: *Assembler, o: Operand, line: []const u8) !Rm {
        return switch (o) {
            .reg => |r| .{ .reg = r.n },
            .mem => |m| .{ .mem = m },
            else => self.fail("register or memory operand", line),
        };
    }

    fn imm32(self: *Assembler, v: i64, line: []const u8) !i32 {
        if (v < -0x80000000 or v > 0xffffffff) return self.fail("immediate doesn't fit in 32 bits", line);
        return #trunc(i32, v);
    }
};

// ---------------------------------------------------------------- 表

const TwoRegs = struct { src: RegOp, dst: RegOp };
const FixedOp = struct { name: []const u8, bytes: []const u8 };
const AluName = struct { n: []const u8, op: Asm.Alu };
const ShiftName = struct { n: []const u8, op: Asm.Shift };
const UnaryName = struct { n: []const u8, op: Asm.Unary };
const CondName = struct { n: []const u8, c: Cond };

// 没有操作数（或者整条固定）的指令
fn fixed(mn: []const u8) ?[]const u8 {
    const table = [_]FixedOp{
        .{ .name = "ret", .bytes = &.{0xC3} },          .{ .name = "retq", .bytes = &.{0xC3} },
        .{ .name = "ud2", .bytes = &.{ 0x0F, 0x0B } },  .{ .name = "int3", .bytes = &.{0xCC} },
        .{ .name = "nop", .bytes = &.{0x90} },          .{ .name = "pause", .bytes = &.{ 0xF3, 0x90 } },
        .{ .name = "cpuid", .bytes = &.{ 0x0F, 0xA2 } }, .{ .name = "xgetbv", .bytes = &.{ 0x0F, 0x01, 0xD0 } },
        .{ .name = "rdtsc", .bytes = &.{ 0x0F, 0x31 } }, .{ .name = "fninit", .bytes = &.{ 0xDB, 0xE3 } },
        .{ .name = "syscall", .bytes = &.{ 0x0F, 0x05 } }, .{ .name = "hlt", .bytes = &.{0xF4} },
        .{ .name = "cld", .bytes = &.{0xFC} },          .{ .name = "std", .bytes = &.{0xFD} },
        .{ .name = "mfence", .bytes = &.{ 0x0F, 0xAE, 0xF0 } }, .{ .name = "lfence", .bytes = &.{ 0x0F, 0xAE, 0xE8 } },
        .{ .name = "sfence", .bytes = &.{ 0x0F, 0xAE, 0xF8 } }, .{ .name = "leave", .bytes = &.{0xC9} },
        .{ .name = "leaveq", .bytes = &.{0xC9} },       .{ .name = "cqto", .bytes = &.{ 0x48, 0x99 } },
        .{ .name = "cltq", .bytes = &.{ 0x48, 0x98 } }, .{ .name = "cltd", .bytes = &.{0x99} },
        .{ .name = "movsb", .bytes = &.{0xA4} },        .{ .name = "stosb", .bytes = &.{0xAA} },
        .{ .name = "rep movsb", .bytes = &.{ 0xF3, 0xA4 } }, .{ .name = "rep stosb", .bytes = &.{ 0xF3, 0xAA } },
        .{ .name = "rep movsq", .bytes = &.{ 0xF3, 0x48, 0xA5 } }, .{ .name = "rep stosq", .bytes = &.{ 0xF3, 0x48, 0xAB } },
        // x87（std/crt/libm/x87.bsl）
        .{ .name = "fsin", .bytes = &.{ 0xD9, 0xFE } },  .{ .name = "fcos", .bytes = &.{ 0xD9, 0xFF } },
        .{ .name = "fptan", .bytes = &.{ 0xD9, 0xF2 } }, .{ .name = "fpatan", .bytes = &.{ 0xD9, 0xF3 } },
        .{ .name = "fyl2x", .bytes = &.{ 0xD9, 0xF1 } }, .{ .name = "f2xm1", .bytes = &.{ 0xD9, 0xF0 } },
        .{ .name = "fscale", .bytes = &.{ 0xD9, 0xFD } }, .{ .name = "frndint", .bytes = &.{ 0xD9, 0xFC } },
        .{ .name = "fprem", .bytes = &.{ 0xD9, 0xF8 } }, .{ .name = "fprem1", .bytes = &.{ 0xD9, 0xF5 } },
        .{ .name = "fld1", .bytes = &.{ 0xD9, 0xE8 } },  .{ .name = "fldpi", .bytes = &.{ 0xD9, 0xEB } },
        .{ .name = "fldln2", .bytes = &.{ 0xD9, 0xED } }, .{ .name = "fldlg2", .bytes = &.{ 0xD9, 0xEC } },
        .{ .name = "fldl2e", .bytes = &.{ 0xD9, 0xEA } }, .{ .name = "fchs", .bytes = &.{ 0xD9, 0xE0 } },
        .{ .name = "fabs", .bytes = &.{ 0xD9, 0xE1 } },  .{ .name = "fsqrt", .bytes = &.{ 0xD9, 0xFA } },
        .{ .name = "fldz", .bytes = &.{ 0xD9, 0xEE } },  .{ .name = "fxam", .bytes = &.{ 0xD9, 0xE5 } },
        .{ .name = "ftst", .bytes = &.{ 0xD9, 0xE4 } },
    };
    for e in table {
        if (e.name == mn) return e.bytes;
    }
    return null;
}

// 带宽度后缀的名字（去掉后缀以后）
fn known(base: []const u8) bool {
    if (alu(base) != null or shift(base) != null or unary(base) != null) return true;
    const names = [_][]const u8{ "mov", "movabs", "lea", "push", "pop", "test", "xchg", "bswap", "bsf", "bsr", "inc", "dec" };
    for n in names {
        if (n == base) return true;
    }
    return false;
}

const MemOnly = enum { fnstcw, fldcw, stmxcsr, ldmxcsr, fldt, fstpt };

// %st、%st(i) 是寄存器栈的第几个
fn st_index(s: []const u8) ?u8 {
    if (s == "%st") return 0;
    if (s.len == 6 and s.starts_with("%st(") and s[5] == ')' and s[4] >= '0' and s[4] <= '7') return s[4] - '0';
    return null;
}

fn mem_only(mn: []const u8) ?MemOnly {
    if (mn == "fldt") return .fldt;
    if (mn == "fstpt") return .fstpt;
    if (mn == "fnstcw") return .fnstcw;
    if (mn == "fldcw") return .fldcw;
    if (mn == "stmxcsr") return .stmxcsr;
    if (mn == "ldmxcsr") return .ldmxcsr;
    return null;
}

fn alu(base: []const u8) ?Asm.Alu {
    const t = [_]AluName{ .{ .n = "add", .op = .add }, .{ .n = "or", .op = .or_ }, .{ .n = "adc", .op = .adc }, .{ .n = "sbb", .op = .sbb }, .{ .n = "and", .op = .and_ }, .{ .n = "sub", .op = .sub }, .{ .n = "xor", .op = .xor }, .{ .n = "cmp", .op = .cmp } };
    for e in t {
        if (e.n == base) return e.op;
    }
    return null;
}

fn shift(base: []const u8) ?Asm.Shift {
    const t = [_]ShiftName{ .{ .n = "shl", .op = .shl }, .{ .n = "sal", .op = .shl }, .{ .n = "shr", .op = .shr }, .{ .n = "sar", .op = .sar }, .{ .n = "rol", .op = .rol }, .{ .n = "ror", .op = .ror } };
    for e in t {
        if (e.n == base) return e.op;
    }
    return null;
}

fn unary(base: []const u8) ?Asm.Unary {
    const t = [_]UnaryName{ .{ .n = "not", .op = .not }, .{ .n = "neg", .op = .neg }, .{ .n = "mul", .op = .mul }, .{ .n = "imul", .op = .imul }, .{ .n = "div", .op = .div }, .{ .n = "idiv", .op = .idiv } };
    for e in t {
        if (e.n == base) return e.op;
    }
    return null;
}

const Ext = struct { from: Width, to: Width, signed: bool };

// movzbl、movswq、movslq 这些（AT&T 的写法：源宽度、目标宽度两个后缀）
fn extension(mn: []const u8) ?Ext {
    if (mn == "movslq") return .{ .from = .d, .to = .q, .signed = true };
    if (mn.len != 6 or !mn.starts_with("mov") or (mn[3] != 'z' and mn[3] != 's')) return null;
    const from = suffix(mn[4]) ?? return null;
    const to = suffix(mn[5]) ?? return null;
    if (from != .b and from != .w) return null;
    return .{ .from, .to, .signed = mn[3] == 's' };
}

fn suffix(c: u8) ?Width {
    return switch (c) {
        'b' => .b,
        'w' => .w,
        'l' => .d,
        'q' => .q,
        else => null,
    };
}

fn cond(s: []const u8) ?Cond {
    const t = [_]CondName{
        .{ .n = "o", .c = .o },   .{ .n = "no", .c = .no }, .{ .n = "b", .c = .b },   .{ .n = "c", .c = .b },   .{ .n = "nae", .c = .b },
        .{ .n = "ae", .c = .ae }, .{ .n = "nb", .c = .ae }, .{ .n = "nc", .c = .ae }, .{ .n = "e", .c = .e },   .{ .n = "z", .c = .e },
        .{ .n = "ne", .c = .ne }, .{ .n = "nz", .c = .ne }, .{ .n = "be", .c = .be }, .{ .n = "na", .c = .be }, .{ .n = "a", .c = .a },
        .{ .n = "nbe", .c = .a }, .{ .n = "s", .c = .s },   .{ .n = "ns", .c = .ns }, .{ .n = "p", .c = .p },   .{ .n = "pe", .c = .p },
        .{ .n = "np", .c = .np }, .{ .n = "po", .c = .np }, .{ .n = "l", .c = .l },   .{ .n = "nge", .c = .l }, .{ .n = "ge", .c = .ge },
        .{ .n = "nl", .c = .ge }, .{ .n = "le", .c = .le }, .{ .n = "ng", .c = .le }, .{ .n = "g", .c = .g },   .{ .n = "nle", .c = .g },
    };
    for e in t {
        if (e.n == s) return e.c;
    }
    return null;
}

// 寄存器名（不带 %）：通用寄存器的 64 / 32 / 16 / 8 位、xmm0～15
fn register(name: []const u8) ?RegOp {
    const q = [_][]const u8{ "rax", "rcx", "rdx", "rbx", "rsp", "rbp", "rsi", "rdi" };
    const d = [_][]const u8{ "eax", "ecx", "edx", "ebx", "esp", "ebp", "esi", "edi" };
    const w = [_][]const u8{ "ax", "cx", "dx", "bx", "sp", "bp", "si", "di" };
    const b = [_][]const u8{ "al", "cl", "dl", "bl", "spl", "bpl", "sil", "dil" };
    for i in [0..8) {
        if (name == q[i]) return .{ .n = i as u8, .w = .q, .kind = .gpr };
        if (name == d[i]) return .{ .n = i as u8, .w = .d, .kind = .gpr };
        if (name == w[i]) return .{ .n = i as u8, .w = .w, .kind = .gpr };
        if (name == b[i]) return .{ .n = i as u8, .w = .b, .kind = .gpr };
    }
    if (name.starts_with("xmm")) {
        const n = fmt.parse_int(u8, name[3..], 10) catch return null;
        return if (n < 16) .{ .n = n, .w = .q, .kind = .xmm } else null;
    }
    if (name.len >= 2 and name[0] == 'r') { // r8～r15 加 d / w / b（l 同 b）
        var digits: usize = 1;
        while (digits < name.len and name[digits] >= '0' and name[digits] <= '9') digits += 1;
        const n = fmt.parse_int(u8, name[1..digits], 10) catch return null;
        if (n < 8 or n > 15) return null;
        const rest = name[digits..];
        const width: Width = if (rest.len == 0) .q else if (rest == "d") .d else if (rest == "w") .w else if (rest == "b" or rest == "l") .b else return null;
        return .{ .n = n, .w = width, .kind = .gpr };
    }
    return null;
}

// 操作数里第一个通用寄存器的宽度（没有后缀时按它定）
fn reg_width(ops: []const Operand) ?Width {
    for o in ops {
        if (o == .reg and o.reg.kind == .gpr) return o.reg.w;
    }
    return null;
}

fn strip_percent(s: []const u8) []const u8 {
    return if (s.len > 0 and s[0] == '%') s[1..] else s;
}

fn strip_comment(line: []const u8) []const u8 {
    return if (line.index_of_byte('#')) |i| line[0..i] else line;
}

fn first_space(s: []const u8) ?usize {
    for ch, i in s, [0..) {
        if (ch == ' ' or ch == '\t') return i;
    }
    return null;
}

fn is_digits(s: []const u8) bool {
    if (s.len == 0) return false;
    for ch in s {
        if (ch < '0' or ch > '9') return false;
    }
    return true;
}

const LabelAt = struct { name: []const u8, rest: []const u8 };

// 开头的 名字: （名字是字母、数字、_、.、$；% 开头的不是：%gs:0x20）
fn label_of(s: []const u8) ?LabelAt {
    for ch, i in s, [0..) {
        if (ch == ':') {
            if (i == 0) return null;
            return .{ .name = s[0..i], .rest = s[i + 1 ..].trim() };
        }
        const ok = (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '_' or ch == '.' or ch == '$';
        if (!ok) return null;
    }
    return null;
}

// 整数：十进制、0x 十六进制，可以带负号，几项用 + - 连起来
fn parse_number(s0: []const u8) ?i64 {
    const s = s0.trim();
    if (s.len == 0) return null;
    var total: i64 = 0;
    var i: usize = 0;
    var sign: i64 = 1;
    var any = false;
    while (i < s.len) {
        while (i < s.len and (s[i] == ' ' or s[i] == '\t')) i += 1;
        if (i < s.len and (s[i] == '-' or s[i] == '+')) {
            sign = if (s[i] == '-') -1 else 1;
            i += 1;
            while (i < s.len and (s[i] == ' ' or s[i] == '\t')) i += 1;
        }
        const start = i;
        while (i < s.len and s[i] != '+' and s[i] != '-' and s[i] != ' ' and s[i] != '\t') i += 1;
        const tok = s[start..i];
        if (tok.len == 0) return null;
        const v = if (tok.len > 2 and tok[0] == '0' and (tok[1] == 'x' or tok[1] == 'X'))
            (fmt.parse_int(u64, tok[2..], 16) catch return null)
        else
            (fmt.parse_int(u64, tok, 10) catch return null);
        total +%= sign *% #bit_cast(i64, v);
        sign = 1;
        any = true;
    }
    return if (any) total else null;
}

// 符号[+-数]：最后一个不在开头的 + / -
fn last_sign(s: []const u8) ?usize {
    var i = s.len;
    while (i > 1) {
        i -= 1;
        if (s[i] == '+' or s[i] == '-') return i;
    }
    return null;
}

// 按逗号切操作数（括号里的逗号不算）
const OperandSplit = struct {
    rest: []const u8,

    fn next(self: *OperandSplit) ?[]const u8 {
        if (self.rest.trim().len == 0) return null;
        var depth: u32 = 0;
        for ch, i in self.rest, [0..) {
            if (ch == '(') depth += 1;
            if (ch == ')' and depth > 0) depth -= 1;
            if (ch == ',' and depth == 0) {
                const out = self.rest[0..i];
                self.rest = self.rest[i + 1 ..];
                return out;
            }
        }
        const out = self.rest;
        self.rest = "";
        return out;
    }
};
// ---------------------------------------------------------------- 测试（期望的字节：同样的一行用 clang 汇编、llvm-objcopy 取出；tools/gen/x64_vectors.py 生成，别手改）

fn assembles(line: []const u8, want: []const u8) bool {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    var a = Asm.init(&arena);
    var s = Assembler.init(&arena, &a, |_| => 0);
    s.text(line) catch return false;
    return a.bytes() == want;
}

test "x64 汇编器：传送和地址" {
    try #expect(assembles("movq %rax, %rbx", &.{ 0x48, 0x89, 0xc3 }));
    try #expect(assembles("movl %ecx, %r8d", &.{ 0x41, 0x89, 0xc8 }));
    try #expect(assembles("movb %al, %sil", &.{ 0x40, 0x88, 0xc6 }));
    try #expect(assembles("movw %dx, %r15w", &.{ 0x66, 0x41, 0x89, 0xd7 }));
    try #expect(assembles("movq -8(%rbp), %rax", &.{ 0x48, 0x8b, 0x45, 0xf8 }));
    try #expect(assembles("movl 16(%rsp), %r12d", &.{ 0x44, 0x8b, 0x64, 0x24, 0x10 }));
    try #expect(assembles("movq (%r13), %rdx", &.{ 0x49, 0x8b, 0x55, 0x00 }));
    try #expect(assembles("movq 0x1000(%rbx,%rcx,8), %rax", &.{ 0x48, 0x8b, 0x84, 0xcb, 0x00, 0x10, 0x00, 0x00 }));
    try #expect(assembles("movq %r9, -400(%rbp)", &.{ 0x4c, 0x89, 0x8d, 0x70, 0xfe, 0xff, 0xff }));
    try #expect(assembles("movw %dx, 2(%rax)", &.{ 0x66, 0x89, 0x50, 0x02 }));
    try #expect(assembles("movl $1, %eax", &.{ 0xb8, 0x01, 0x00, 0x00, 0x00 }));
    try #expect(assembles("movl $-1, %edi", &.{ 0xbf, 0xff, 0xff, 0xff, 0xff }));
    try #expect(assembles("movabsq $0x123456789, %rcx", &.{ 0x48, 0xb9, 0x89, 0x67, 0x45, 0x23, 0x01, 0x00, 0x00, 0x00 }));
    try #expect(assembles("movq $-1, -16(%rbp)", &.{ 0x48, 0xc7, 0x45, 0xf0, 0xff, 0xff, 0xff, 0xff }));
    try #expect(assembles("movb $7, (%rsp)", &.{ 0xc6, 0x04, 0x24, 0x07 }));
    try #expect(assembles("movq %gs:0x20, %rax", &.{ 0x65, 0x48, 0x8b, 0x04, 0x25, 0x20, 0x00, 0x00, 0x00 }));
    try #expect(assembles("movq %fs:0, %r9", &.{ 0x64, 0x4c, 0x8b, 0x0c, 0x25, 0x00, 0x00, 0x00, 0x00 }));
    try #expect(assembles("leaq 24(%rsp), %rcx", &.{ 0x48, 0x8d, 0x4c, 0x24, 0x18 }));
    try #expect(assembles("leaq (%rsi,%rcx), %r11", &.{ 0x4c, 0x8d, 0x1c, 0x0e }));
    try #expect(assembles("leaq _tls_used(%rip), %rax", &.{ 0x48, 0x8d, 0x05, 0x00, 0x00, 0x00, 0x00 }));
    try #expect(assembles("pushq %rbp", &.{0x55}));
    try #expect(assembles("pushq %r12", &.{ 0x41, 0x54 }));
    try #expect(assembles("popq %r15", &.{ 0x41, 0x5f }));
    try #expect(assembles("movzbl %sil, %eax", &.{ 0x40, 0x0f, 0xb6, 0xc6 }));
    try #expect(assembles("movzwq -2(%rbp), %r9", &.{ 0x4c, 0x0f, 0xb7, 0x4d, 0xfe }));
    try #expect(assembles("movsbq %al, %rax", &.{ 0x48, 0x0f, 0xbe, 0xc0 }));
    try #expect(assembles("movslq %edx, %rcx", &.{ 0x48, 0x63, 0xca }));
    try #expect(assembles("movq %xmm0, %rax", &.{ 0x66, 0x48, 0x0f, 0x7e, 0xc0 }));
    try #expect(assembles("movq %rax, %xmm1", &.{ 0x66, 0x48, 0x0f, 0x6e, 0xc8 }));
    try #expect(assembles("movd %xmm3, %ecx", &.{ 0x66, 0x0f, 0x7e, 0xd9 }));
}

test "x64 汇编器：算术和位运算" {
    try #expect(assembles("addq %rcx, %rax", &.{ 0x48, 0x01, 0xc8 }));
    try #expect(assembles("subl %r11d, %r10d", &.{ 0x45, 0x29, 0xda }));
    try #expect(assembles("cmpb %dil, %sil", &.{ 0x40, 0x38, 0xfe }));
    try #expect(assembles("xorl %eax, %eax", &.{ 0x31, 0xc0 }));
    try #expect(assembles("addq -8(%rbp), %rax", &.{ 0x48, 0x03, 0x45, 0xf8 }));
    try #expect(assembles("orq %rax, -8(%rbp)", &.{ 0x48, 0x09, 0x45, 0xf8 }));
    try #expect(assembles("andq $0xff, %rcx", &.{ 0x48, 0x81, 0xe1, 0xff, 0x00, 0x00, 0x00 }));
    try #expect(assembles("cmpl $7, %edx", &.{ 0x83, 0xfa, 0x07 }));
    try #expect(assembles("subq $40, %rsp", &.{ 0x48, 0x83, 0xec, 0x28 }));
    try #expect(assembles("subq $0x1000, %rcx", &.{ 0x48, 0x81, 0xe9, 0x00, 0x10, 0x00, 0x00 }));
    try #expect(assembles("orq $0, (%rcx)", &.{ 0x48, 0x83, 0x09, 0x00 }));
    try #expect(assembles("cmpq %rsi, %rdi", &.{ 0x48, 0x39, 0xf7 }));
    try #expect(assembles("testq %rax, %rax", &.{ 0x48, 0x85, 0xc0 }));
    try #expect(assembles("testl $0x200, %ecx", &.{ 0xf7, 0xc1, 0x00, 0x02, 0x00, 0x00 }));
    try #expect(assembles("shlq $3, %rax", &.{ 0x48, 0xc1, 0xe0, 0x03 }));
    try #expect(assembles("sarl $1, %edx", &.{ 0xd1, 0xfa }));
    try #expect(assembles("shrq %cl, %r8", &.{ 0x49, 0xd3, 0xe8 }));
    try #expect(assembles("rolw $8, %ax", &.{ 0x66, 0xc1, 0xc0, 0x08 }));
    try #expect(assembles("notq %rcx", &.{ 0x48, 0xf7, 0xd1 }));
    try #expect(assembles("negl %eax", &.{ 0xf7, 0xd8 }));
    try #expect(assembles("mulq %rcx", &.{ 0x48, 0xf7, 0xe1 }));
    try #expect(assembles("divq %r8", &.{ 0x49, 0xf7, 0xf0 }));
    try #expect(assembles("idivl %r9d", &.{ 0x41, 0xf7, 0xf9 }));
    try #expect(assembles("imulq %rcx, %rax", &.{ 0x48, 0x0f, 0xaf, 0xc1 }));
    try #expect(assembles("imulq $24, %rdx, %rax", &.{ 0x48, 0x6b, 0xc2, 0x18 }));
    try #expect(assembles("incl %eax", &.{ 0xff, 0xc0 }));
    try #expect(assembles("decq (%rdi)", &.{ 0x48, 0xff, 0x0f }));
    try #expect(assembles("bswapq %rax", &.{ 0x48, 0x0f, 0xc8 }));
    try #expect(assembles("bsfq %rcx, %rax", &.{ 0x48, 0x0f, 0xbc, 0xc1 }));
    try #expect(assembles("cmovneq %rcx, %rax", &.{ 0x48, 0x0f, 0x45, 0xc1 }));
    try #expect(assembles("sete %al", &.{ 0x0f, 0x94, 0xc0 }));
    try #expect(assembles("setb %r10b", &.{ 0x41, 0x0f, 0x92, 0xc2 }));
    try #expect(assembles("xchgq %rax, (%rdi)", &.{ 0x48, 0x87, 0x07 }));
    try #expect(assembles("adcq %rdx, %rax", &.{ 0x48, 0x11, 0xd0 }));
    try #expect(assembles("sbbq $0, %rcx", &.{ 0x48, 0x83, 0xd9, 0x00 }));
}

test "x64 汇编器：固定的和别的" {
    try #expect(assembles("ret", &.{0xc3}));
    try #expect(assembles("ud2", &.{ 0x0f, 0x0b }));
    try #expect(assembles("int3", &.{0xcc}));
    try #expect(assembles("pause", &.{ 0xf3, 0x90 }));
    try #expect(assembles("cpuid", &.{ 0x0f, 0xa2 }));
    try #expect(assembles("xgetbv", &.{ 0x0f, 0x01, 0xd0 }));
    try #expect(assembles("rdtsc", &.{ 0x0f, 0x31 }));
    try #expect(assembles("fninit", &.{ 0xdb, 0xe3 }));
    try #expect(assembles("syscall", &.{ 0x0f, 0x05 }));
    try #expect(assembles("mfence", &.{ 0x0f, 0xae, 0xf0 }));
    try #expect(assembles("cqto", &.{ 0x48, 0x99 }));
    try #expect(assembles("rep movsb", &.{ 0xf3, 0xa4 }));
    try #expect(assembles("rep stosb", &.{ 0xf3, 0xaa }));
    try #expect(assembles("fnstcw 4(%rsp)", &.{ 0xd9, 0x7c, 0x24, 0x04 }));
    try #expect(assembles("fldcw 4(%rsp)", &.{ 0xd9, 0x6c, 0x24, 0x04 }));
    try #expect(assembles("fldt (%rax)", &.{ 0xdb, 0x28 }));
    try #expect(assembles("fstpt 8(%rdi)", &.{ 0xdb, 0x7f, 0x08 }));
    try #expect(assembles("fsin", &.{ 0xd9, 0xfe }));
    try #expect(assembles("fyl2x", &.{ 0xd9, 0xf1 }));
    try #expect(assembles("fnstsw %ax", &.{ 0xdf, 0xe0 }));
    try #expect(assembles("fxch %st(1)", &.{ 0xd9, 0xc9 }));
    try #expect(assembles("fstp %st(1)", &.{ 0xdd, 0xd9 }));
    try #expect(assembles("fstp %st(0)", &.{ 0xdd, 0xd8 }));
    try #expect(assembles("fld %st(0)", &.{ 0xd9, 0xc0 }));
    try #expect(assembles("fadd %st(0), %st", &.{ 0xd8, 0xc0 }));
    try #expect(assembles("fsub %st(1), %st", &.{ 0xd8, 0xe1 }));
    try #expect(assembles("faddp", &.{ 0xde, 0xc1 }));
    try #expect(assembles("fmulp %st, %st(1)", &.{ 0xde, 0xc9 }));
    try #expect(assembles("fucomip %st(2), %st", &.{ 0xdf, 0xea }));
    try #expect(assembles("fxam", &.{ 0xd9, 0xe5 }));
    try #expect(assembles("stmxcsr (%rsp)", &.{ 0x0f, 0xae, 0x1c, 0x24 }));
    try #expect(assembles("ldmxcsr 8(%rsp)", &.{ 0x0f, 0xae, 0x54, 0x24, 0x08 }));
    try #expect(assembles("callq *%r12", &.{ 0x41, 0xff, 0xd4 }));
    try #expect(assembles("jmpq *%rax", &.{ 0xff, 0xe0 }));
    try #expect(assembles("callq *8(%rax)", &.{ 0xff, 0x50, 0x08 }));
    try #expect(assembles("callq bs_linux_start", &.{ 0xe8, 0x00, 0x00, 0x00, 0x00 }));
    try #expect(assembles("jmp memcpy", &.{ 0xe9, 0x00, 0x00, 0x00, 0x00 }));
    try #expect(assembles("movups %xmm6, 0(%rsp)", &.{ 0x0f, 0x11, 0x34, 0x24 }));
    try #expect(assembles("movups 16(%rsp), %xmm15", &.{ 0x44, 0x0f, 0x10, 0x7c, 0x24, 0x10 }));
    try #expect(assembles("movaps %xmm7, -32(%rbp)", &.{ 0x0f, 0x29, 0x7d, 0xe0 }));
    try #expect(assembles("movdqu (%rax), %xmm1", &.{ 0xf3, 0x0f, 0x6f, 0x08 }));
    try #expect(assembles("pushq 0x08(%r10)", &.{ 0x41, 0xff, 0x72, 0x08 }));
    try #expect(assembles("popq (%rsp)", &.{ 0x8f, 0x04, 0x24 }));
    try #expect(assembles("pushq $0", &.{ 0x6a, 0x00 }));
    try #expect(assembles("pushq $-1", &.{ 0x6a, 0xff }));
    try #expect(assembles("pushq $0x12345", &.{ 0x68, 0x45, 0x23, 0x01, 0x00 }));
    try #expect(assembles("leaq 0(%rip), %rax", &.{ 0x48, 0x8d, 0x05, 0x00, 0x00, 0x00, 0x00 }));
    try #expect(assembles("movq 16(%rip), %rcx", &.{ 0x48, 0x8b, 0x0d, 0x10, 0x00, 0x00, 0x00 }));
}
