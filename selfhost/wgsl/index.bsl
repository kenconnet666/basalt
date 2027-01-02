//*
WebGPU 的着色器语言 WGSL（文本）：从 HIR 直接出（LLVM 没有 WGSL 后端，用户 2026-12-18 定的 WebGPU 目标，推荐自己出 WGSL，plan.md）。
目标 wgsl-webgpu（arch spirv 的“GPU 的逻辑寻址”那一支：@kernel、gpu.Buffer、gpu.global_id() 这些检查规则和 spirv-vulkan 的一样，
os 是 webgpu）。子集（计算核）：标量 f32 / i32 / u32 / bool（f16 要 enable f16；8、16 位的整数用 32 位的装、算完收回来，只是不能放在缓冲里；
没有 64 位的，用到报错）、枚举、向量、数组、
结构体、存储缓冲、@shared、屏障、控制流（if / switch / while / for 展开的 while / break / continue / return）、数学内建。
可空是 { 有没有, 值 } 的小结构体；switch 表达式、?? 这些要先做几句的，提到外面那句前面去——所以同一个式子里写在它左边的调用反而在它后面做，
看得出来的只有两边都改同一个变量的。算得对不对由 tools/check/gpu_same.py --wgsl 查。
和 SPIR-V 那条路的差别（WebGPU 的规则）：没有 push constant——数参数放进一个 uniform 的结构体（绑定在缓冲后面）；
存储缓冲、uniform 是模块里的全局变量（名字带入口的名字）；存储缓冲不能当函数参数：带缓冲参数的辅助函数按调用时传的缓冲各出一份（缓冲参数指着调用处的那个模块级变量）。
*//

import std.core.mem;
import std.core.fmt;
import std.core.text.ascii;
import std.core.collections.{HashMap, RawList, Set};
import basalt.front.hir;
import basalt.front.types;
import basalt.front.types.{Type};
import basalt.front.checker.{World};

// 缓冲参数的辅助函数按调用时传的缓冲各出一份（WGSL 的存储缓冲不能当函数参数，指针参数要 unrestricted_pointer_parameters 这个还没普及的特性）：
// 辅助函数里的缓冲参数指着调用处给的那个模块级变量
const Alias = struct { local: *hir.Local, name: []const u8 };
const Spec = struct { f: *hir.Function, name: []const u8, aliases: []const Alias };

// WGSL 没有、按类型各出一个的小函数的体：x、y 是参数。{T} 是 x 的类型，{U}、{F} 是同样多分量的 u32、f32，{bits} 是位数，
// {ones} 是那么多位的 1。signed 是有符号的写法（不写就同一个）；second 是 y 的类型
// narrow 是比 32 位窄的写法（32 位里算完看装不装得下）；gives 是结果的类型，{O} 是可空的 T
const Helper = struct {
    name: []const u8, body: []const u8, signed: []const u8 = "", narrow: []const u8 = "", second: []const u8 = "",
    gives: []const u8 = "{T}",
};

const helpers = [_]Helper{
    .{ .name = "run", .body = "return x;" }, // 见 Gen.loose
    // 一半的往远离 0 的方向（WGSL 的 round 是取偶）
    .{ .name = "round", .body = "let t = trunc(x); return select(t, t + sign(x), abs(x - t) >= {T}(0.5));" },
    .{
        .name = "copy_sign", .second = "{T}",
        .body = "return select(abs(x), -abs(x), (bitcast<{U}>({F}(y)) >> {U}(31u)) != {U}(0u));",
    },
    .{ // 连乘，次序同处理器上的（pow 的底数是负的没有定义）
        .name = "powi", .second = "i32",
        .body = "var r = {T}(1.0); var b = x; var n = bitcast<u32>(abs(y)); loop { if ((n & 1u) != 0u) { r = r * b; } n = n >> 1u; if (n == 0u) { break; } b = b * b; } return select(r, {T}(1.0) / r, y < 0);",
    },
    .{
        .name = "rotl", .second = "{T}",
        .body = "let s = y % {T}({bits}); return ((x << s) | (x >> (({T}({bits}) - s) % {T}({bits})))) & {T}({ones});",
    },
    .{
        .name = "rotr", .second = "{T}",
        .body = "let s = y % {T}({bits}); return ((x >> s) | (x << (({T}({bits}) - s) % {T}({bits})))) & {T}({ones});",
    },
    .{
        .name = "swap_bytes",
        .body = "return ((x << {U}(24u)) | ((x << {U}(8u)) & {T}(0xff0000u)) | ((x >> {U}(8u)) & {T}(0xff00u)) | (x >> {U}(24u))) >> {U}(32u - {bits});",
    },
    .{ // 整数的 **
        .name = "pow", .second = "u32",
        .body = "var r = {T}(1); var b = x; var n = y; loop { if ((n & 1u) != 0u) { r = r * b; } n = n >> 1u; if (n == 0u) { break; } b = b * b; } return r;",
    },
    // 32 位的饱和运算（窄的在 32 位里算完再卡，见 binary）
    .{
        .name = "add_sat", .second = "{T}",
        .body = "let s = x + y; return select(s, {T}(0xffffffffu), s < x);",
        .signed = "let s = x + y; return select(s, (x >> {U}(31u)) ^ {T}(2147483647), ((x ^ s) & (y ^ s)) < {T}(0));",
    },
    .{
        .name = "sub_sat", .second = "{T}",
        .body = "return select(x - y, {T}(0u), x < y);",
        .signed = "let s = x - y; return select(s, (x >> {U}(31u)) ^ {T}(2147483647), ((x ^ y) & (x ^ s)) < {T}(0));",
    },
    .{
        .name = "mul_sat", .second = "{T}",
        .body = "let s = x * y; return select(s, {T}(0xffffffffu), (x != {T}(0u)) & (s / max(x, {T}(1u)) != y));",
        .signed = "let a = bitcast<{U}>(abs(x)); let b = bitcast<{U}>(abs(y)); let s = a * b; let m = bitcast<{U}>(x ^ y) >> {U}(31u); let over = ((a != {U}(0u)) & (s / max(a, {U}(1u)) != b)) | (s > {U}(2147483647u) + m); return select(x * y, ((x ^ y) >> {U}(31u)) ^ {T}(2147483647), over);",
    },
    .{
        .name = "checked_add", .second = "{T}", .gives = "{O}",
        .body = "let s = x + y; return {O}(s >= x, s);",
        .signed = "let s = x + y; return {O}(((x ^ s) & (y ^ s)) >= 0, s);",
        .narrow = "let s = x + y; return {O}(s >= {least} && s <= {most}, s);",
    },
    .{
        .name = "checked_sub", .second = "{T}", .gives = "{O}",
        .body = "return {O}(x >= y, x - y);",
        .signed = "let s = x - y; return {O}(((x ^ y) & (x ^ s)) >= 0, s);",
        .narrow = "let s = x - y; return {O}(s >= {least} && s <= {most}, s);",
    },
    .{
        .name = "checked_mul", .second = "{T}", .gives = "{O}",
        .body = "let s = x * y; return {O}(x == 0u || s / max(x, 1u) == y, s);",
        .signed = "let a = bitcast<u32>(abs(x)); let b = bitcast<u32>(abs(y)); let s = a * b; let m = bitcast<u32>(x ^ y) >> 31u; return {O}((a == 0u || s / max(a, 1u) == b) && s <= 2147483647u + m, x * y);",
        .narrow = "let s = x * y; return {O}(s >= {least} && s <= {most}, s);",
    },
    .{
        .name = "shl_sat", .second = "{U}",
        .body = "let s = x << y; return select(s, {T}(0xffffffffu), (s >> y) != x);",
        .signed = "let s = x << y; return select(s, (x >> {U}(31u)) ^ {T}(2147483647), (s >> y) != x);",
    },
};

const Gen = struct {
    @arena a: mem.Allocator,
    w: *World,
    out: RawList(u8) = .{},
    capture: ?*RawList(u8) = null, // 非空时 put 写这里（入口的体先生成一遍）
    errors: RawList([]const u8) = .{},
    // 当前入口：缓冲参数是哪个模块级的变量、数参数从哪个 uniform 取
    kernel: ?*hir.Function = null,
    structs: RawList(*const Type) = .{},
    aliases: RawList(Alias) = .{}, // 正在生成的辅助函数的份里，缓冲参数 → 调用处给的缓冲
    specs: RawList(Spec) = .{}, // 要生成的（调用处发现的）和已经发现的
    spec_next: usize = 0,
    loop: ?*hir.While = null, // 正在写哪个循环的体
    switches: u32 = 0,
    depth: usize = 1, // 正在写的这句缩进几层（表达式里带的语句照着写）
    named: HashMap(*hir.Local, []const u8) = .{}, // 局部变量的名字：同一个函数里重名的（贴进来的、编译器起的）后面加号
    taken: Set([]const u8) = .{},
    made: Set([]const u8) = .{}, // 出过的小函数（helpers）的名字
    extra: RawList(u8) = .{}, // 它们的文本
    atomic_params: RawList(*hir.Local) = .{}, // 被原子内建访问过的缓冲参数：WGSL 里元素是 atomic<T>，读写也要经 atomicLoad / atomicStore

    fn put(self: *Gen, s: []const u8) void {
        if (self.capture) |c| c.append_slice(self.a, s) else self.out.append_slice(self.a, s);
    }

    fn line(self: *Gen, depth: usize, s: []const u8) void {
        for _ in [0..depth) { self.put("    "); }
        self.put(s);
        self.put("\n");
    }

    fn fail(self: *Gen, what: []const u8) void {
        self.errors.push(self.a, what);
    }

    // WGSL 的类型名；不认的记错、给 "i32"
    fn ty(self: *Gen, t: *const Type) []const u8 {
        switch (t.data) {
            .bool_ => return "bool",
            .int => |i| {
                if (i.is_size) return if (i.is_signed) "i32" else "u32"; // usize / isize：GPU 的下标、长度，WGSL 里 32 位
                if (i.bits == 32) return if (i.is_signed) "i32" else "u32";
                if (i.bits < 32 and i.bits >= 1) return if (i.is_signed) "i32" else "u32"; // 窄的整数（u8、i16）用 32 位的装，会超出的运算之后收回来（fit）
                self.fail(fmt.alloc_print(self.a, $"WGSL has no {types.type_name(self.a, t)} (integers are 32 bit)"));
                return "i32";
            },
            .float => |k| {
                if (k == .f32) return "f32";
                if (k == .f16) return "f16";
                self.fail(fmt.alloc_print(self.a, $"WGSL has no {types.type_name(self.a, t)} (f32 and f16 only)"));
                return "f32";
            },
            .vector => |v| {
                const e = self.ty(v.elem);
                if (v.rows > 0) return fmt.alloc_print(self.a, $"mat{v.len}x{v.rows}<{e}>");
                return fmt.alloc_print(self.a, $"vec{v.len}<{e}>");
            },
            .array => |arr| return fmt.alloc_print(self.a, $"array<{self.ty(arr.elem)}, {arr.len}>"),
            .enum_ => return self.ty(types.int_repr(#const_cast(t)).!),
            .optional => |of| { // 可空：{ 有没有, 值 } 的小结构体（declare_structs）
                if (of.data in .{ .pointer, .slice, .function, .closure }) {
                    self.fail(fmt.alloc_print(self.a, $"WGSL can't express the type {types.type_name(self.a, t)}"));
                    return "i32";
                }
                self.note_struct(t);
                return self.struct_name(t);
            },
            .struct_ => {
                self.note_struct(t);
                return self.struct_name(t);
            },
            .gpu_buffer => |g| return fmt.alloc_print(self.a, $"array<{self.kept(g.elem)}>"),
            .gpu_tex => |g| return if (g.elem) |e| fmt.alloc_print(
                self.a,
                $"{if (g.dim == 1) "texture_3d" else if (g.dim == 2) "texture_2d_array" else if (g.dim == 3) "texture_1d" else if (g.dim == 4) "texture_cube" else "texture_2d"}<{self.ty(e)}>"
            )
                else "sampler",
            else => {
                self.fail(fmt.alloc_print(self.a, $"WGSL can't express the type {types.type_name(self.a, t)}"));
                return "i32";
            },
        }
    }

    // 放在缓冲里的类型：窄的整数在宿主那边是 1、2 个字节，WGSL 的缓冲只有 4 个字节的，读写会串
    fn kept(self: *Gen, t: *const Type) []const u8 {
        if (self.has_narrow(t)) |n| self.fail(fmt.alloc_print(
            self.a,
            $"a buffer of {types.type_name(self.a, t)} holds {types.type_name(self.a, n)}, and WGSL has only 32-bit integers in buffers: pack them into u32"
        ));
        return self.ty(t);
    }

    fn has_narrow(self: *Gen, t: *const Type) ?*const Type {
        switch (t.data) {
            .int => |i| return if (!i.is_size and i.bits < 32) t else null,
            .vector => |v| return self.has_narrow(v.elem),
            .array => |arr| return self.has_narrow(arr.elem),
            .struct_ => |st| {
                for f in st.fields.items { if (self.has_narrow(f.ty)) |n| return n; }
                return null;
            },
            else => return null,
        }
    }

    // 32 位里算完的窄整数收回自己的宽度：无符号的去掉高位，有符号的移上去再移回来（带着符号）
    fn fit(self: *Gen, t: *const Type, raw: []const u8) []const u8 {
        const one = types.scalar_of(#const_cast(t));
        if (one.data != .int or one.data.int.is_size or one.data.int.bits >= 32) return raw;
        const n = one.data.int.bits;
        const text = self.loose(t, raw);
        if (!one.data.int.is_signed)
            return fmt.alloc_print(
                self.a, $"({text} & {self.each(t, fmt.alloc_print(self.a, $"{((1 as u64) << (n as u6)) - 1}u"))})"
            );
        const by = self.each_u32(t, 32 - n);
        return fmt.alloc_print(self.a, $"(({text} << {by}) >> {by})");
    }

    // WGSL 里常量的算式溢出、移掉了位是编译错误（2147483647i + 1i、2i << 31u），这边的规矩是回绕：
    // 全是常量的经一个原样返回的小函数，它就不当常量算
    fn loose(self: *Gen, t: *const Type, x: []const u8) []const u8 {
        // 运行时的名字都带下划线（l_、g_、f_、bs_、…_v），入口的几个号除外
        if (x.contains("_") or x.contains("gid") or x.contains("lid") or x.contains("wid") or x.contains("nwg"))
            return x;
        return self.helped("run", t, x, null);
    }

    // 一个数，t 是向量时每个分量都是它
    fn each(self: *Gen, t: *const Type, one: []const u8) []const u8 {
        return if (t.data == .vector) fmt.alloc_print(self.a, $"{self.ty(t)}({one})") else one;
    }

    // 移的位数：WGSL 要 u32（向量的要同样多分量的 u32）
    fn each_u32(self: *Gen, t: *const Type, n: u32) []const u8 {
        return if (t.data == .vector) fmt.alloc_print(self.a, $"vec{t.data.vector.len}<u32>({n}u)")
            else fmt.alloc_print(self.a, $"{n}u");
    }

    // WGSL 没有的运算：按类型各出一个小函数（参数只算一遍）、调它。名字 bs_<运算>_<类型>_<位数>
    fn helped(self: *Gen, what: []const u8, t: *const Type, x: []const u8, y: ?[]const u8) []const u8 {
        const row = helpers.find(|h| => h.name == what).!;
        const one = types.scalar_of(#const_cast(t));
        const signed = one.data == .int and one.data.int.is_signed;
        const width = bits_of(one);
        const ty = self.ty(t);
        var name: RawList(u8) = .{};
        name.append_slice(self.a, fmt.alloc_print(self.a, $"bs_{what}_"));
        for ch in ty { if (ascii.is_alnum(ch)) name.push(self.a, ch); }
        name.append_slice(self.a, fmt.alloc_print(self.a, $"_{width}"));
        if (!self.made.contains(name.items)) {
            _ = self.made.put(self.a, name.items);
            const body = if (width < 32 and row.narrow.len > 0) row.narrow
                else if (signed and row.signed.len > 0) row.signed else row.body;
            const optional = row.gives == "{O}";
            const top = ((1 as i64) << (width - (if (signed) 1 as u32 else 0)) as u6) - 1;
            const second = if (row.second.len > 0) fmt.alloc_print(self.a, $", y: {row.second}") else "";
            var whole = fmt.alloc_print(self.a, $"fn {name.items}(x: {ty}{second}) -> {row.gives} {{ {body} }}\n");
            const words = [_].{ []const u8, []const u8 }{
                .{ "{T}", ty },
                .{ "{O}", if (optional) self.ty(self.w.types.optional(#const_cast(t))) else "" },
                .{ "{least}", if (signed) fmt.alloc_print(self.a, $"{-top - 1}") else "0u" },
                .{ "{most}", if (signed) fmt.alloc_print(self.a, $"{top}") else fmt.alloc_print(self.a, $"{top}u") },
                .{ "{U}", self.shaped(t, "u32") },
                .{ "{F}", self.shaped(t, "f32") },
                .{ "{bits}", fmt.alloc_print(self.a, $"{width}u") },
                .{ "{ones}", fmt.alloc_print(self.a, $"{((1 as u64) << (width as u6)) - 1}u") },
            };
            for w in words { whole = whole.replace(self.a, w.0, w.1); }
            self.extra.append_slice(self.a, whole);
        }
        return if (y) |second| fmt.alloc_print(self.a, $"{name.items}({x}, {second})")
            else fmt.alloc_print(self.a, $"{name.items}({x})");
    }

    // t 是向量时同样多分量的 one，不是就是 one
    fn shaped(self: *Gen, t: *const Type, one: []const u8) []const u8 {
        return if (t.data == .vector) fmt.alloc_print(self.a, $"vec{t.data.vector.len}<{one}>") else one;
    }

    // 两个数的运算：WGSL 有的直接写，窄的整数收回自己的宽度，饱和的：窄的在 32 位里算完卡住、32 位的经小函数
    fn binary(self: *Gen, op: hir.BinOp, t: *const Type, left: []const u8, y: []const u8) []const u8 {
        const one = types.scalar_of(#const_cast(t));
        const x = if (one.data == .int) self.loose(t, left) else left;
        const bits = bits_of(one);
        const signed = one.data == .int and one.data.int.is_signed;
        if (op in .{ .add_sat, .sub_sat, .mul_sat, .shl_sat }) {
            if (bits == 32 or !signed and op == .sub_sat)
                return self.helped(
                    #tag_name(op), t, x,
                    if (op == .shl_sat) fmt.alloc_print(self.a, $"{self.shaped(t, "u32")}({y})") else y
                );
            const sign: []const u8 = if (op == .add_sat) "+"
                else if (op == .sub_sat) "-"
                else if (op == .mul_sat) "*"
                else "<<";
            const most = ((1 as i64) << (bits - (if (signed) 1 as u32 else 0)) as u6) - 1;
            const whole = self.ty(t);
            if (!signed) return fmt.alloc_print(self.a, $"min({x} {sign} {y}, {whole}({most}u))");
            return fmt.alloc_print(self.a, $"clamp({x} {sign} {y}, {whole}({-most - 1}), {whole}({most}))");
        }
        if (op == .pow) return self.fit(t, self.helped("pow", t, x, fmt.alloc_print(self.a, $"u32({y})")));
        const sign: []const u8 = switch (op) {
            .add, .add_wrap => "+",
            .sub, .sub_wrap => "-",
            .mul, .mul_wrap => "*",
            .div => "/",
            .rem => "%",
            .band => "&",
            .bor => "|",
            .bxor => "^",
            .shl => "<<",
            .shr => ">>",
            else => {
                self.fail(fmt.alloc_print(self.a, $"the operator {op} has no WGSL form"));
                return "0";
            },
        };
        const r = fmt.alloc_print(self.a, $"({x} {sign} {y})");
        return if (op in .{ .add_wrap, .sub_wrap, .mul_wrap, .shl }) self.fit(t, r) else r;
    }

    // 按位照搬成另一个类型：32 位的有现成的；窄的整数之间就是换宽度、换符号
    fn bits_as(self: *Gen, to: *const Type, from: *const Type, x: []const u8) []const u8 {
        const a = types.scalar_of(#const_cast(from));
        const b = types.scalar_of(#const_cast(to));
        if (a.data == .int and b.data == .int and (from.data == .vector) == (to.data == .vector))
            return self.fit(to, fmt.alloc_print(self.a, $"{self.ty(to)}({x})"));
        if (bits_of(a) != 32 or bits_of(b) != 32)
            self.fail(fmt.alloc_print(
                self.a,
                $"#bit_cast from {types.type_name(self.a, from)} to {types.type_name(self.a, to)} has no WGSL form"
            ));
        return fmt.alloc_print(self.a, $"bitcast<{self.ty(to)}>({x})");
    }

    fn struct_name(self: *Gen, t: *const Type) []const u8 {
        var s = types.type_name(self.a, t);
        var out: RawList(u8) = .{};
        if (t.data == .optional) out.append_slice(self.a, "Maybe"); // ?i32 → Maybe_i32
        for ch in s {
            out.push(
                self.a,
                if ((ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9')) ch else '_'
            );
        }
        return out.to_owned_slice(self.a);
    }

    fn note_struct(self: *Gen, t: *const Type) void {
        for d in self.structs.items { if (d == t) return; }
        self.structs.push(self.a, t);
    }

    // 局部变量在 WGSL 里的名字：前面加 l_，避开保留字。编译器起的（switch 表达式、贴进来的函数里的）常常重名，后来的加号
    fn local_name(self: *Gen, l: *hir.Local) []const u8 {
        if (self.named.get(l)) |own| return own;
        var out: RawList(u8) = .{};
        out.append_slice(self.a, "l_");
        for ch in l.name { out.push(self.a, if (ascii.is_alnum(ch) or ch == '_') ch else '_'); }
        const plain = out.to_owned_slice(self.a);
        var own = plain;
        var n: u32 = 2;
        while (self.taken.contains(own)) : (n += 1) { own = fmt.alloc_print(self.a, $"{plain}_{n}"); }
        _ = self.taken.put(self.a, own);
        self.named.put(self.a, l, own);
        return own;
    }

    // 换一个函数写：里面的名字重新算
    fn fresh_names(self: *Gen) void {
        self.named.clear();
        self.taken.clear();
    }

    fn fn_name(self: *Gen, f: *hir.Function) []const u8 {
        var out: RawList(u8) = .{};
        out.append_slice(self.a, "f_");
        for ch in f.symbol {
            out.push(
                self.a,
                if ((ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '_') ch
                    else '_'
            );
        }
        return out.to_owned_slice(self.a);
    }

    fn global_name(self: *Gen, g: *hir.Global) []const u8 {
        var out: RawList(u8) = .{};
        out.append_slice(self.a, "g_");
        for ch in g.symbol {
            out.push(
                self.a,
                if ((ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '_') ch
                    else '_'
            );
        }
        return out.to_owned_slice(self.a);
    }

    fn param_buffer_name(self: *Gen, k: *hir.Function, l: *hir.Local) []const u8 {
        return fmt.alloc_print(self.a, $"{self.fn_name(k)}__{self.local_name(l)}");
    }

    fn int_lit(self: *Gen, v: i512, t: *const Type) []const u8 {
        _ = self.ty(t); // 装不下的类型（u64、saturate 里的 u33）记错
        const own = types.int_repr(#const_cast(t));
        if (own != null and !own.data.int.is_signed) return fmt.alloc_print(self.a, $"{v}u");
        if (v == -2147483648) return "i32(-2147483648)"; // 带 i 的先看减号后面那个，装不下
        return fmt.alloc_print(self.a, $"{v}i");
    }

    fn jump(self: *Gen, depth: usize, how: []const u8, to: ?*hir.While) void {
        if (to != null and self.loop != null and to != self.loop)
            self.fail(fmt.alloc_print(
                self.a,
                $"a '{how}' of an outer loop has no WGSL form: put the inner loop in a function and return from it"
            ));
        self.line(depth, fmt.alloc_print(self.a, $"{how};"));
    }

    fn float_lit(self: *Gen, v: f64, t: *const Type) []const u8 {
        const suffix = if (t.data == .float and t.data.float == .f16) "h" else "f";
        // 整数值的浮点常量也要带小数点
        var text = fmt.alloc_print(self.a, $"{v}");
        var has_dot = false;
        for ch in text { if (ch == '.' or ch == 'e' or ch == 'E') has_dot = true; }
        if (!has_dot) text = fmt.alloc_print(self.a, $"{text}.0");
        return fmt.alloc_print(self.a, $"{text}{suffix}");
    }

    fn cmpop(op: hir.CmpOp) []const u8 {
        return switch (op) {
            .eq => "==",
            .ne => "!=",
            .lt => "<",
            .le => "<=",
            .gt => ">",
            .ge => ">=",
        };
    }

    // 外面那句写出去以前先放一个临时的：给出它的名字
    fn temp(self: *Gen, t: *const Type, init: ?[]const u8) []const u8 {
        self.switches += 1;
        const own = fmt.alloc_print(self.a, $"bs_on_{self.switches}");
        const start = if (init) |x| fmt.alloc_print(self.a, $" = {x}") else "";
        self.line(self.depth, fmt.alloc_print(self.a, $"var {own}: {self.ty(t)}{start};"));
        return own;
    }

    // 分支里：先做 value 要先做的几句，再放进 own
    fn branch(self: *Gen, own: []const u8, value: *hir.Expr) void {
        self.depth += 1;
        self.line(self.depth, fmt.alloc_print(self.a, $"{own} = {self.expr(value)};"));
        self.depth -= 1;
    }

    // 表达式的 WGSL 文本
    fn expr(self: *Gen, e: *hir.Expr) []const u8 {
        switch (e.data) {
            .int => |v| return if (e.ty.data == .float) self.float_lit(v as f64, e.ty) else self.int_lit(v, e.ty),
            .float => |v| return self.float_lit(v, e.ty),
            .bool_ => |v| return if (v) "true" else "false",
            .local => |l| {
                if (l.is_param and l.ty.data == .gpu_buffer) {
                    for al in self.aliases.items {
                        if (al.local == l) return al.name;
                    }
                }
                if (l.is_param) {
                    if (self.kernel) |k| {
                        if (l.ty.data == .gpu_buffer) return self.param_buffer_name(k, l);
                        return fmt.alloc_print(self.a, $"{self.fn_name(k)}__params.{self.local_name(l)}");
                    }
                }
                return self.local_name(l);
            },
            .global => |g| return self.global_name(g),
            .field => |f| {
                const base = self.expr(f.base);
                switch (f.base.ty.data) {
                    .vector => return fmt.alloc_print(self.a, $"{base}.{vector_component(f.index)}"),
                    .struct_ => |s| return fmt.alloc_print(self.a, $"{base}.{s.fields.items[f.index].name}"),
                    else => {
                        self.fail("field access on an unsupported type");
                        return base;
                    },
                }
            },
            .index => |ix| {
                if (ix.base.ty.data == .gpu_buffer and ix.base.ty.data.gpu_buffer.uniform) return self.expr(ix.base); // uniform 块就是一个值：camera[0] 是 camera
                if (self.atomic_buffer(ix.base))
                    return fmt.alloc_print(self.a, $"atomicLoad(&{self.expr(ix.base)}[{self.expr(ix.index)}])");
                return fmt.alloc_print(self.a, $"{self.expr(ix.base)}[{self.expr(ix.index)}]");
            },
            .binary => |b| {
                return self.binary(b.op, e.ty, self.expr(b.lhs), self.expr(b.rhs));
            },
            .compare => |c| return fmt.alloc_print(self.a, $"({self.expr(c.lhs)} {cmpop(c.op)} {self.expr(c.rhs)})"),
            .logical => |l| {
                const left = self.expr(l.lhs);
                if (!has_stmts(l.rhs))
                    return fmt.alloc_print(self.a, $"({left} {if (l.is_and) "&&" else "||"} {self.expr(l.rhs)})");
                const own = self.temp(e.ty, left); // 右边要先做几句的：左边定了就不做
                self.line(self.depth, fmt.alloc_print(self.a, $"if ({if (l.is_and) "" else "!"}{own}) {{"));
                self.branch(own, l.rhs);
                self.line(self.depth, "}");
                return own;
            },
            .unary => |u| {
                const one = types.scalar_of(#const_cast(e.ty));
                const x = if (one.data == .int) self.loose(e.ty, self.expr(u.operand)) else self.expr(u.operand);
                return switch (u.op) {
                    // 无符号的没有前面的减号
                    .neg, .neg_wrap => if (one.data == .int and !one.data.int.is_signed)
                        self.fit(e.ty, fmt.alloc_print(self.a, $"({self.ty(e.ty)}(0u) - {x})"))
                    else self.fit(e.ty, fmt.alloc_print(self.a, $"(-{x})")),
                    .not => fmt.alloc_print(self.a, $"(!{x})"),
                    .bnot => self.fit(e.ty, fmt.alloc_print(self.a, $"(~{x})")),
                };
            },
            .cast => |c| {
                switch (c.kind) {
                    .int_resize => return self.bits_as(e.ty, c.value.ty, self.expr(c.value)),
                    .int_to_float, .float_to_int, .float_resize, .bool_to_int => return fmt.alloc_print(
                        self.a, $"{self.ty(e.ty)}({self.expr(c.value)})"
                    ),
                    .slice_to_const, .const_cast, .error_set => return self.expr(c.value),
                    else => {
                        self.fail("this kind of cast has no WGSL form");
                        return self.expr(c.value);
                    },
                }
            },
            .if_expr => |x| {
                // select 只收标量、向量，两边都算
                const flat = types.scalar_of(e.ty).data in .{ .bool_, .int, .float, .enum_ };
                if (flat and !has_stmts(x.then) and !has_stmts(x.otherwise))
                    return fmt.alloc_print(
                        self.a, $"select({self.expr(x.otherwise)}, {self.expr(x.then)}, {self.expr(x.cond)})"
                    );
                const cond = self.expr(x.cond);
                const own = self.temp(e.ty, null);
                self.line(self.depth, fmt.alloc_print(self.a, $"if ({cond}) {{"));
                self.branch(own, x.then);
                self.line(self.depth, "} else {");
                self.branch(own, x.otherwise);
                self.line(self.depth, "}");
                return own;
            },
            .len => |x| {
                if (x.ty.data is .array arr) return fmt.alloc_print(self.a, $"{arr.len}u");
                self.fail("a slice's length has no WGSL form: pass the count as a parameter");
                return "0u";
            },
            .call => |c| {
                var args: RawList(u8) = .{};
                defer args.deinit(self.a);
                if (c.callee.body == null) // 光线查询这些：由 .spv 的后处理补体，WGSL 里没有
                    self.fail(fmt.alloc_print(self.a, $"'{c.callee.decl.name}' has no WGSL form"));
                if (has_buffer_param(c.callee)) return self.specialized_call(c.callee, c.args);
                for a, i in c.args, [0..) {
                    if (i != 0) args.append_slice(self.a, ", ");
                    args.append_slice(self.a, self.expr(a));
                }
                return fmt.alloc_print(self.a, $"{self.fn_name(c.callee)}({args.items})");
            },
            .struct_init => |xs| {
                var args: RawList(u8) = .{};
                defer args.deinit(self.a);
                for x, i in xs, [0..) {
                    if (i != 0) args.append_slice(self.a, ", ");
                    args.append_slice(self.a, self.expr(x));
                }
                return fmt.alloc_print(self.a, $"{self.ty(e.ty)}({args.items})");
            },
            .array_init => |xs| {
                var args: RawList(u8) = .{};
                defer args.deinit(self.a);
                for x, i in xs, [0..) {
                    if (i != 0) args.append_slice(self.a, ", ");
                    args.append_slice(self.a, self.expr(x));
                }
                return fmt.alloc_print(self.a, $"{self.ty(e.ty)}({args.items})");
            },
            // 表达式里带的语句（switch 表达式、贴进来的函数、?? 的左边存一下）：外面那句还没写出去，先写在它前面
            .stmt_expr => |se| {
                self.block(se.body, self.depth);
                return self.expr(se.value ?? return "");
            },
            .opt_wrap => |x| return fmt.alloc_print(self.a, $"{self.ty(e.ty)}(true, {self.expr(x)})"),
            .opt_none => {
                if (e.ty.data != .optional) return "0";
                return fmt.alloc_print(self.a, $"{self.ty(e.ty)}(false, {self.ty(e.ty.data.optional)}())");
            },
            .opt_has => |x| return fmt.alloc_print(self.a, $"{self.expr(x)}.has"),
            .opt_value => |x| return fmt.alloc_print(self.a, $"{self.expr(x.opt)}.v"),
            .undef => return fmt.alloc_print(self.a, $"{self.ty(e.ty)}()"),
            .intrinsic => |n| return self.intrinsic(e, n),
            else => {
                self.fail(fmt.alloc_print(
                    self.a, $"an expression the WGSL backend doesn't support yet ({#tag_name(e.data)})"
                ));
                return "0";
            },
        }
    }

    // 表达式是不是原子缓冲（本入口的缓冲参数、被原子内建访问过的）
    fn atomic_buffer(self: *Gen, e: *hir.Expr) bool {
        if (e.data != .local) return false;
        for l in self.atomic_params.items { if (l == e.data.local) return true; }
        return false;
    }

    // 原子内建的第一个实参 &b[i]：记下 b 是原子缓冲，给出 &name[i]
    fn atomic_target(self: *Gen, addr: *hir.Expr) []const u8 {
        if (addr.data == .addr_of and addr.data.addr_of.data == .index) {
            const ix = addr.data.addr_of.data.index;
            if (ix.base.data == .local and ix.base.data.local.ty.data == .gpu_buffer) {
                if (!self.atomic_buffer(ix.base)) self.atomic_params.push(self.a, ix.base.data.local);
                return fmt.alloc_print(self.a, $"&{self.expr(ix.base)}[{self.expr(ix.index)}]");
            }
        }
        self.fail("an atomic operation on something other than a buffer element");
        return "0";
    }

    // 纹理的坐标实参：2D、3D 照原样；2D 数组的 WGSL 是“二维坐标, 层”两个实参（我们的第三个分量是层）
    fn tex_coord(self: *Gen, tex: *hir.Expr, coord: *hir.Expr) []const u8 {
        const c = self.expr(coord);
        if (tex.ty.data == .gpu_tex and tex.ty.data.gpu_tex.dim == 2)
            return fmt.alloc_print(self.a, $"{c}.xy, i32({c}.z)");
        return c;
    }

    fn vector_component(i: u32) []const u8 {
        return switch (i) {
            0 => "x",
            1 => "y",
            2 => "z",
            else => "w",
        };
    }

    fn intrinsic(self: *Gen, e: *hir.Expr, n: hir.Intrinsic) []const u8 {
        const args = n.args;
        if (n.op in .{ .reduce_and, .reduce_or } and args[0].ty.data.vector.elem.data == .bool_) // 比较出来的一串真假
            return fmt.alloc_print(self.a, $"{if (n.op == .reduce_and) "all" else "any"}({self.expr(args[0])})");
        switch (n.op) {
            .gpu_sample => return fmt.alloc_print(
                self.a, $"textureSample({self.expr(args[0])}, {self.expr(args[1])}, {self.tex_coord(args[0], args[2])})"
            ),
            .gpu_sample_level => return fmt.alloc_print(
                self.a,
                $"textureSampleLevel({self.expr(args[0])}, {self.expr(args[1])}, {self.tex_coord(args[0], args[2])}, {self.expr(args[3])})"
            ),
            .gpu_load => return fmt.alloc_print(
                self.a, $"textureLoad({self.expr(args[0])}, {self.tex_coord(args[0], args[1])}, {self.expr(args[2])})"
            ),
            .gpu_global_id => return "gid",
            .gpu_local_id => return "lid",
            .gpu_group_id => return "wid",
            .gpu_num_groups => return "nwg",
            .gpu_vertex_index => return "vertex_index_v",
            .gpu_instance_index => return "instance_index_v",
            .gpu_frag_coord => return "frag_coord_v",
            .gpu_ddx => return fmt.alloc_print(self.a, $"dpdx({self.expr(args[0])})"),
            .gpu_ddy => return fmt.alloc_print(self.a, $"dpdy({self.expr(args[0])})"),
            .sqrt, .floor, .ceil, .trunc, .sin, .cos, .tan, .asin, .acos, .atan, .exp, .exp2, .log, .log2, .abs, .min,
            .max, .atan2, .pow, .fma => {
                const name: []const u8 = switch (n.op) {
                    .sqrt => "sqrt",
                    .floor => "floor",
                    .ceil => "ceil",
                    .trunc => "trunc",
                    .sin => "sin",
                    .cos => "cos",
                    .tan => "tan",
                    .asin => "asin",
                    .acos => "acos",
                    .atan => "atan",
                    .exp => "exp",
                    .exp2 => "exp2",
                    .log => "log",
                    .log2 => "log2",
                    .abs => "abs",
                    .min => "min",
                    .max => "max",
                    .atan2 => "atan2",
                    .pow => "pow",
                    else => "fma",
                };
                var list: RawList(u8) = .{};
                defer list.deinit(self.a);
                for x, i in args, [0..) {
                    if (i != 0) list.append_slice(self.a, ", ");
                    list.append_slice(self.a, self.expr(x));
                }
                return fmt.alloc_print(self.a, $"{name}({list.items})");
            },
            .splat => return fmt.alloc_print(self.a, $"{self.ty(e.ty)}({self.expr(args[0])})"),
            .reduce_add => return fmt.alloc_print(
                self.a, $"dot({self.expr(args[0])}, {self.ty(args[0].ty)}(1))"
            ),
            .atomic_load => return fmt.alloc_print(self.a, $"atomicLoad({self.atomic_target(args[0])})"),
            .atomic_store => {
                self.fail("a bare atomic store expression (use it as a statement)");
                return "0";
            },
            .atomic_rmw => {
                const op = n.atomic_op().!.rmw.op;
                const name: []const u8 = switch (op) {
                    .add => "atomicAdd",
                    .sub => "atomicSub",
                    .and_ => "atomicAnd",
                    .or_ => "atomicOr",
                    .xor => "atomicXor",
                    .min => "atomicMin",
                    .max => "atomicMax",
                    .xchg => "atomicExchange",
                    else => {
                        self.fail(fmt.alloc_print(self.a, $"the atomic operation {op} has no WGSL form"));
                        return "0";
                    },
                };
                return fmt.alloc_print(self.a, $"{name}({self.atomic_target(args[0])}, {self.expr(args[1])})");
            },
            .round, .byte_swap => return self.helped(
                if (n.op == .round) "round" else "swap_bytes", args[0].ty, self.expr(args[0]), null
            ),
            .copy_sign, .powi, .rotl, .rotr => return self.helped(
                #tag_name(n.op), args[0].ty, self.expr(args[0]), self.expr(args[1])
            ),
            .checked_add, .checked_sub, .checked_mul => return self.helped(
                #tag_name(n.op), args[0].ty, self.expr(args[0]), self.expr(args[1])
            ),
            .round_even => return fmt.alloc_print(self.a, $"round({self.expr(args[0])})"),
            .bit_cast => return self.bits_as(e.ty, args[0].ty, self.expr(args[0])),
            // 数位的：给的是 u32；窄的整数装在 32 位里，多出来的那些位先去掉
            .pop_count, .clz, .ctz => {
                if (args[0].ty.data == .vector) { // 分量都是 32 位的，给的还是那样的向量
                    const how = if (n.op == .pop_count) "countOneBits"
                        else if (n.op == .clz) "countLeadingZeros"
                        else "countTrailingZeros";
                    return fmt.alloc_print(self.a, $"{how}({self.expr(args[0])})");
                }
                const spare = 32 - bits_of(args[0].ty);
                const x = fmt.alloc_print(self.a, $"u32({self.loose(args[0].ty, self.expr(args[0]))})");
                const own = if (spare == 0) x else fmt.alloc_print(self.a, $"({x} << {spare}u)");
                return switch (n.op) {
                    .pop_count => fmt.alloc_print(self.a, $"countOneBits({own})"),
                    .clz => fmt.alloc_print(self.a, $"min(countLeadingZeros({own}), {32 - spare}u)"),
                    else => fmt.alloc_print(self.a, $"min(countTrailingZeros({x}), {32 - spare}u)"),
                };
            },
            .bit_reverse => {
                const spare = 32 - bits_of(types.scalar_of(args[0].ty));
                const all = fmt.alloc_print(self.a, $"reverseBits({self.expr(args[0])})");
                return if (spare == 0) all
                    else fmt.alloc_print(self.a, $"({all} >> {self.each_u32(args[0].ty, spare)})");
            },
            .black_box => return self.expr(args[0]),
            .bounds => return self.expr(args[0]), // 运行时的下标（v[i]）：值就是它自己，GPU 上不查越界
            else => {
                self.fail(fmt.alloc_print(self.a, $"the builtin {n.op} has no WGSL form"));
                return "0";
            },
        }
    }

    // ---------------------------------------------------------------- 语句

    fn block(self: *Gen, b: *hir.Block, depth: usize) void {
        for s in b.stmts.items {
            self.stmt(s, depth);
            if (leaves(s)) return; // return 后面的语句 WGSL 不收
        }
    }

    fn body(self: *Gen, s: ?*hir.Stmt, depth: usize) void {
        const st = s ?? return;
        if (st.data == .block) {
            self.block(st.data.block, depth);
        } else {
            self.stmt(st, depth);
        }
    }

    fn stmt(self: *Gen, s: *hir.Stmt, depth: usize) void {
        self.depth = depth;
        switch (s.data) {
            .expr => |e| {
                if (e.data is .stmt_expr se and (se.value == null or e.ty.data == .void_)) {
                    self.block(se.body, depth);
                } else if (e.data == .intrinsic and e.data.intrinsic.op == .gpu_barrier) {
                    self.line(depth, "workgroupBarrier();");
                } else if (e.data == .intrinsic and e.data.intrinsic.op == .gpu_discard) {
                    self.line(depth, "discard;");
                } else if (e.data == .intrinsic and e.data.intrinsic.op == .gpu_set_position) {
                    self.line(depth, fmt.alloc_print(self.a, $"position_v = {self.expr(e.data.intrinsic.args[0])};"));
                } else if (e.data == .call) {
                    self.line(depth, fmt.alloc_print(self.a, $"{self.expr(e)};"));
                } else {
                    self.line(depth, fmt.alloc_print(self.a, $"_ = {self.expr(e)};"));
                }
            },
            .var_ => |v| {
                const name = self.local_name(v.local);
                const t = self.ty(v.local.ty);
                if (v.init) |i| {
                    self.line(depth, fmt.alloc_print(self.a, $"var {name}: {t} = {self.expr(i)};"));
                } else {
                    self.line(depth, fmt.alloc_print(self.a, $"var {name}: {t};"));
                }
            },
            .assign => |x| {
                if (x.lhs.data == .index and self.atomic_buffer(x.lhs.data.index.base)) {
                    const ix = x.lhs.data.index;
                    self.line(
                        depth,
                        fmt.alloc_print(
                            self.a, $"atomicStore(&{self.expr(ix.base)}[{self.expr(ix.index)}], {self.expr(x.rhs)});"
                        )
                    );
                } else {
                    self.line(depth, fmt.alloc_print(self.a, $"{self.expr(x.lhs)} = {self.expr(x.rhs)};"));
                }
            },
            .compound_assign => |x| {
                const to = self.expr(x.lhs);
                self.line(
                    depth, fmt.alloc_print(self.a, $"{to} = {self.binary(x.op, x.lhs.ty, to, self.expr(x.rhs))};")
                );
            },
            .block => |b| {
                self.line(depth, "{");
                self.block(b, depth + 1);
                self.line(depth, "}");
            },
            .if_ => |i| {
                if (i.cond.data == .bool_) { // if (comptime …)：只有一边，不写 if（不然 WGSL 说走得到函数的末尾、那里没有 return）
                    if (if (i.cond.data.bool_) i.then else i.otherwise) |only| {
                        self.line(depth, "{");
                        self.body(only, depth + 1);
                        self.line(depth, "}");
                    }
                    return;
                }
                self.line(depth, fmt.alloc_print(self.a, $"if ({self.expr(i.cond)}) {{"));
                self.body(i.then, depth + 1);
                if (i.otherwise) |o| {
                    self.line(depth, "} else {");
                    self.body(o, depth + 1);
                }
                self.line(depth, "}");
            },
            .switch_ => |sw| {
                // 写成一串 if：WGSL 的 switch 里 break 是出 switch，不是出外面的循环
                self.switches += 1;
                const on = fmt.alloc_print(self.a, $"bs_on_{self.switches}");
                self.line(depth, fmt.alloc_print(self.a, $"let {on} = {self.expr(sw.subject)};"));
                var some = false;
                for x in sw.cases {
                    if (x.errors.len > 0) self.fail("a switch on an error has no WGSL form");
                    var hit: RawList(u8) = .{};
                    for v in x.values {
                        const glue: []const u8 = if (hit.items.len > 0) " || " else "";
                        hit.append_slice(
                            self.a, fmt.alloc_print(self.a, $"{glue}{on} == {self.int_lit(v, sw.subject.ty)}")
                        );
                    }
                    for r in x.ranges {
                        const glue: []const u8 = if (hit.items.len > 0) " || " else "";
                        const lo = self.int_lit(r.lo, sw.subject.ty);
                        hit.append_slice(
                            self.a,
                            fmt.alloc_print(
                                self.a, $"{glue}({on} >= {lo} && {on} <= {self.int_lit(r.hi, sw.subject.ty)})"
                            )
                        );
                    }
                    self.line(depth, fmt.alloc_print(self.a, $"{if (some) "} else " else ""}if ({hit.items}) {{"));
                    self.body(x.body, depth + 1);
                    some = true;
                }
                if (sw.otherwise) |o| {
                    self.line(depth, if (some) "} else {" else "{");
                    self.body(o, depth + 1);
                    some = true;
                }
                if (some) self.line(depth, "}");
            },
            .while_ => |w| {
                const outer = self.loop;
                self.loop = w;
                defer self.loop = outer;
                self.line(depth, "loop {");
                if (w.cond) |c| self.line(depth + 1, fmt.alloc_print(self.a, $"if (!({self.expr(c)})) {{ break; }}"));
                self.body(w.body, depth + 1);
                if (w.cont) |c| {
                    self.line(depth + 1, "continuing {");
                    self.stmt(c, depth + 2);
                    self.line(depth + 1, "}");
                }
                if (w.once) self.line(depth + 1, "break;");
                self.line(depth, "}");
            },
            .break_ => |to| self.jump(depth, "break", to.target),
            .continue_ => |c| self.jump(depth, "continue", c.target),
            .return_ => |r| {
                if (r.value) |v| self.line(depth, fmt.alloc_print(self.a, $"return {self.expr(v)};"))
                else self.line(depth, "return;");
            },
            .unreachable_ => self.line(depth, "// unreachable"),
            else => self.fail("a statement the WGSL backend doesn't support yet"),
        }
    }

    // ---------------------------------------------------------------- 函数

    fn declare_structs(self: *Gen) void {
        var i: usize = 0;
        while (i < self.structs.items.len) : (i += 1) { // 声明时可能又碰到别的结构体：接着排
            const t = self.structs.items[i];
            if (t.data is .optional of) {
                self.put(fmt.alloc_print(
                    self.a, $"struct {self.struct_name(t)} {{\n    has: bool,\n    v: {self.ty(of)},\n}};\n\n"
                ));
                continue;
            }
            const info = t.data.struct_;
            self.put(fmt.alloc_print(self.a, $"struct {self.struct_name(t)} {{\n"));
            for f in info.fields.items {
                self.put(fmt.alloc_print(self.a, $"    {f.name}: {self.ty(f.ty)},\n"));
            }
            self.put("};\n\n");
        }
    }

    fn helper(self: *Gen, f: *hir.Function, out: *RawList(u8)) void {
        _ = out;
        if (has_buffer_param(f)) return; // 带缓冲参数的：按调用处各出一份（specialized_call / emit_spec）
        self.emit_function(f, fn_name_of(self, f));
    }

    fn emit_function(self: *Gen, f: *hir.Function, name: []const u8) void {
        self.fresh_names();
        const ret = f.ty.!.data.function.ret;
        var params: RawList(u8) = .{};
        defer params.deinit(self.a);
        var first = true;
        for p in f.params {
            if (p.ty.data == .gpu_buffer) continue; // 份里指着调用处的缓冲
            if (!first) params.append_slice(self.a, ", ");
            first = false;
            params.append_slice(self.a, fmt.alloc_print(self.a, $"{self.local_name(p)}: {self.ty(p.ty)}"));
        }
        const r = if (ret.data == .void_) "" else fmt.alloc_print(self.a, $" -> {self.ty(ret)}");
        self.put(fmt.alloc_print(self.a, $"fn {name}({params.items}){r} {{\n"));
        self.kernel = null;
        self.block(f.body.!, 1);
        // 走不到末尾、可是 WGSL 看不出来的（以 unreachable、转不完的循环结尾）：补一个 return
        const last = f.body.!.stmts.items;
        if (ret.data != .void_ and (last.len == 0 or !leaves(last[last.len - 1])))
            self.line(1, fmt.alloc_print(self.a, $"return {self.ty(ret)}();"));
        self.put("}\n\n");
    }

    // 调用带缓冲参数的辅助函数：缓冲实参（调用处看得见的模块级变量或入口的缓冲）名字拼进份的名字，数实参照常传
    fn specialized_call(self: *Gen, callee: *hir.Function, args: []const *hir.Expr) []const u8 {
        var aliases: RawList(Alias) = .{};
        var name: RawList(u8) = .{};
        name.append_slice(self.a, self.fn_name(callee));
        var plain: RawList(u8) = .{};
        defer plain.deinit(self.a);
        var first = true;
        for p, i in callee.params, [0..) {
            const text = self.expr(args[i]);
            if (p.ty.data == .gpu_buffer) {
                aliases.push(self.a, .{ .local = p, .name = text });
                name.append_slice(self.a, "__");
                name.append_slice(self.a, text);
            } else {
                if (!first) plain.append_slice(self.a, ", ");
                first = false;
                plain.append_slice(self.a, text);
            }
        }
        const full = name.to_owned_slice(self.a);
        var known = false;
        for sp in self.specs.items {
            if (sp.name == full) known = true;
        }
        if (!known) self.specs.push(self.a, .{ .f = callee, .name = full, .aliases = aliases.to_owned_slice(self.a) });
        return fmt.alloc_print(self.a, $"{full}({plain.items})");
    }

    // 还没出的份一个个出（出的时候又会发现新的）
    fn emit_specs(self: *Gen) void {
        while (self.spec_next < self.specs.items.len) {
            const sp = self.specs.items[self.spec_next];
            self.spec_next += 1;
            self.aliases.clear();
            for al in sp.aliases { self.aliases.push(self.a, al); }
            self.emit_function(sp.f, sp.name);
            self.aliases.clear();
        }
    }

    // 体的文本（入口的体先生成一遍：被原子内建访问的缓冲要先知道，声明里元素是 atomic<T>）
    fn kernel_body(self: *Gen, f: *hir.Function) []const u8 {
        var buf: RawList(u8) = .{};
        defer buf.deinit(self.a);
        self.capture = &buf;
        self.kernel = f;
        self.block(f.body.!, 1);
        self.kernel = null;
        self.capture = null;
        return mem.dupe(self.a, u8, buf.items);
    }

    fn entry(self: *Gen, f: *hir.Function) void {
        const k = f.kernel.!;
        const name = self.fn_name(f);
        self.atomic_params.clear();
        self.fresh_names();
        const errors_before = self.errors.items.len;
        _ = self.kernel_body(f); // 第一遍：找原子缓冲
        while (self.errors.items.len > errors_before) _ = self.errors.pop();
        const text = self.kernel_body(f);
        // 模块级的资源：缓冲按先后绑定 0、1……，数参数放进一个 uniform 的结构体（绑定在缓冲后面）
        var binding: u32 = 0;
        var numbers: RawList(*hir.Local) = .{};
        defer numbers.deinit(self.a);
        for p in f.params {
            if (p.ty.data == .gpu_buffer) {
                const g = p.ty.data.gpu_buffer;
                const mode = if (g.writable) "read_write" else "read";
                const elem = g.elem;
                const t = if (self.atomic_buffer_param(p)) fmt.alloc_print(self.a, $"array<atomic<{self.ty(elem)}>>")
                    else self.ty(p.ty);
                self.put(fmt.alloc_print(
                    self.a, $"@group(0) @binding({binding}) var<storage, {mode}> {self.param_buffer_name(f, p)}: {t};\n"
                ));
                binding += 1;
            } else {
                numbers.push(self.a, p);
            }
        }
        if (numbers.items.len != 0) {
            self.put(fmt.alloc_print(self.a, $"struct {name}__Params {{\n"));
            for p in numbers.items {
                const own = if (p.ty.data == .struct_) "@align(16) " else ""; // uniform 里的结构体要 16 对齐
                self.put(fmt.alloc_print(self.a, $"    {own}{self.local_name(p)}: {self.ty(p.ty)},\n"));
            }
            self.put("};\n");
            self.put(fmt.alloc_print(
                self.a, $"@group(0) @binding({binding}) var<uniform> {name}__params: {name}__Params;\n"
            ));
        }
        self.put("\n");
        self.put(fmt.alloc_print(self.a, $"@compute @workgroup_size({k[0]}, {k[1]}, {k[2]})\n"));
        self.put(fmt.alloc_print(
            self.a,
            $"fn {name}(@builtin(global_invocation_id) gid_in: vec3<u32>, @builtin(local_invocation_id) lid_in: vec3<u32>, @builtin(workgroup_id) wid_in: vec3<u32>, @builtin(num_workgroups) nwg_in: vec3<u32>) {{\n"
        ));
        self.put("    gid = gid_in;\n    lid = lid_in;\n    wid = wid_in;\n    nwg = nwg_in;\n"); // 线程号放进模块级的私有变量：辅助函数（std.gpu 的 global_id() 这些）里也读得到
        self.put(text);
        self.put("}\n\n");
    }

    // @vertex / @fragment：体照辅助函数生成（helper），入口 名字__entry 包一层：输入按 @location(0、1……) 进，输出放进结构体（@vertex 多一个 @builtin(position)）
    fn stage_entry(self: *Gen, f: *hir.Function) void {
        const vertex = f.stage == 1;
        const name = self.fn_name(f);
        const sig = f.ty.!.data.function;
        var in_params: RawList(u8) = .{};
        var call_args: RawList(u8) = .{};
        defer in_params.deinit(self.a);
        defer call_args.deinit(self.a);
        for p, i in sig.params, [0..) {
            if (i != 0) { in_params.append_slice(self.a, ", "); call_args.append_slice(self.a, ", "); }
            in_params.append_slice(
                self.a,
                fmt.alloc_print(
                    self.a,
                    $"@location({i}){if (!vertex and is_int_io(p)) " @interpolate(flat)" else ""} in{i}: {self.ty(p)}"
                )
            );
            call_args.append_slice(self.a, fmt.alloc_print(self.a, $"in{i}"));
        }
        const builtins = if (vertex) "@builtin(vertex_index) vi_in: u32, @builtin(instance_index) ii_in: u32"
            else "@builtin(position) fc_in: vec4<f32>";
        if (sig.params.len != 0) in_params.append_slice(self.a, ", ");
        in_params.append_slice(self.a, builtins);
        // 输出的结构体
        self.put(fmt.alloc_print(self.a, $"struct {name}__Out {{\n"));
        if (vertex) self.put("    @builtin(position) position: vec4<f32>,\n");
        const ret = sig.ret;
        if (ret.data == .struct_) {
            for fd, j in ret.data.struct_.fields.items, [0..) {
                self.put(fmt.alloc_print(
                    self.a,
                    $"    @location({j}){if (vertex and is_int_io(fd.ty)) " @interpolate(flat)" else ""} o{j}: {self.ty(fd.ty)},\n"
                ));
            }
        } else if (ret.data != .void_) {
            self.put(fmt.alloc_print(
                self.a,
                $"    @location(0){if (vertex and is_int_io(ret)) " @interpolate(flat)" else ""} o0: {self.ty(ret)},\n"
            ));
        }
        self.put("};\n\n");
        self.put(fmt.alloc_print(
            self.a, $"@{if (vertex) "vertex" else "fragment"}\nfn {name}__entry({in_params.items}) -> {name}__Out {{\n"
        ));
        if (vertex) self.put("    vertex_index_v = vi_in;\n    instance_index_v = ii_in;\n")
        else self.put("    frag_coord_v = fc_in;\n");
        self.put(fmt.alloc_print(self.a, $"    var out: {name}__Out;\n"));
        if (ret.data == .struct_) {
            self.put(fmt.alloc_print(self.a, $"    let r = {name}({call_args.items});\n"));
            for fd, j in ret.data.struct_.fields.items, [0..) {
                self.put(fmt.alloc_print(self.a, $"    out.o{j} = r.{fd.name};\n"));
            }
        } else if (ret.data != .void_) {
            self.put(fmt.alloc_print(self.a, $"    out.o0 = {name}({call_args.items});\n"));
        } else {
            self.put(fmt.alloc_print(self.a, $"    {name}({call_args.items});\n"));
        }
        if (vertex) self.put("    out.position = position_v;\n");
        self.put("    return out;\n}\n\n");
    }

    fn atomic_buffer_param(self: *Gen, p: *hir.Local) bool {
        for l in self.atomic_params.items { if (l == p) return true; }
        return false;
    }
};

pub const Result = struct { text: []const u8, errors: []const []const u8 };

// 一个模块里的全部 @kernel（和它们走得到的函数、共享变量）→ WGSL 的文本
pub fn emit(a: mem.Allocator, w: *World) Result {
    var g = Gen{ .a, .w };
    var uses_f16 = false;
    var body: RawList(u8) = .{};
    defer body.deinit(a);
    g.put("var<private> vertex_index_v: u32;\nvar<private> instance_index_v: u32;\nvar<private> frag_coord_v: vec4<f32>;\nvar<private> position_v: vec4<f32>;\n");
    g.put("var<private> gid: vec3<u32>;\nvar<private> lid: vec3<u32>;\nvar<private> wid: vec3<u32>;\nvar<private> nwg: vec3<u32>;\n");
    // 着色器资源（模块变量 @group(g) @binding(b) var x: gpu.Buffer(T) / RwBuffer(T) / Uniform(T)）：用到不用到都声明（WGSL 允许没用的）
    for gl in w.globals.items {
        const at = gl.binding ?? continue;
        const bt = gl.ty ?? continue;
        if (bt.data == .gpu_tex) { // 纹理、采样器：@group(g) @binding(b) var 名字: texture_2d<f32>; / sampler;
            g.put(fmt.alloc_print(a, $"@group({at[0]}) @binding({at[1]}) var {g.global_name(gl)}: {g.ty(bt)};\n"));
            continue;
        }
        if (bt.data != .gpu_buffer) continue;
        const info = bt.data.gpu_buffer;
        const space = if (info.uniform) "uniform" else if (info.writable) "storage, read_write" else "storage, read";
        const shape = if (info.uniform) g.ty(info.elem) else fmt.alloc_print(a, $"array<{g.ty(info.elem)}>");
        g.put(fmt.alloc_print(a, $"@group({at[0]}) @binding({at[1]}) var<{space}> {g.global_name(gl)}: {shape};\n"));
    }
    // 共享变量（工作组内存）
    for gl in w.globals.items {
        if (!gl.shared or gl.ty == null) continue;
        g.put(fmt.alloc_print(a, $"var<workgroup> {g.global_name(gl)}: {g.ty(gl.ty)};\n"));
    }
    g.put("\n");
    // 辅助函数先、入口后（WGSL 的函数可以乱序，但读起来顺）
    var fnbuf = Gen{ .a, .w };
    fnbuf.structs = g.structs;
    for f in w.functions.items {
        if (f.kernel != null or f.body == null or f.comptime_only or f.body_pending) continue;
        if (!w.gpu_live.contains(f)) continue;
        fnbuf.helper(f, &body);
    }
    for f in w.functions.items {
        if (f.body == null) continue;
        if (f.kernel != null) fnbuf.entry(f) else if (f.stage != 0) fnbuf.stage_entry(f);
    }
    fnbuf.emit_specs();
    // 结构体声明要在使用之前（WGSL 不要求，但先放）
    var head = Gen{ .a, .w };
    head.structs = fnbuf.structs;
    head.declare_structs();
    for e in head.errors.items { fnbuf.errors.push(a, e); }
    if (std_text_has(fnbuf.out.items, "f16")) uses_f16 = true;
    var all = RawList(u8){};
    if (uses_f16) all.append_slice(a, "enable f16;\n\n");
    all.append_slice(a, head.out.items);
    all.append_slice(a, g.out.items);
    all.append_slice(a, fnbuf.extra.items);
    all.append_slice(a, fnbuf.out.items);
    for e in g.errors.items { fnbuf.errors.push(a, e); }
    return .{ .text = all.to_owned_slice(a), .errors = fnbuf.errors.to_owned_slice(a) };
}

// 里面有没有要先做几句的（switch 表达式、贴进来的函数）
fn has_stmts(e: *hir.Expr) bool {
    if (e.data == .stmt_expr) return true;
    var any = false;
    hir.each_child(e, |x| => { any = any or has_stmts(x); });
    return any;
}

// 走完这一句一定从函数里出去了（照 WGSL 看得出来的算：两边都 return 的 if、最后一句 return 的块）
fn leaves(s: *hir.Stmt) bool {
    switch (s.data) {
        .return_ => return true,
        .block => |b| {
            for x in b.stmts.items { if (leaves(x)) return true; }
            return false;
        },
        .if_ => |i| {
            if (i.cond.data == .bool_) return leaves((if (i.cond.data.bool_) i.then else i.otherwise) ?? return false);
            return leaves(i.then) and leaves(i.otherwise ?? return false);
        },
        else => return false,
    }
}

// 一个数的位数（usize 在 WGSL 里是 32 位）
fn bits_of(t: *const Type) u32 {
    return switch (t.data) {
        .int => |i| if (i.is_size) 32 else i.bits,
        .float => |f| if (f == .f16) 16 else 32,
        else => 32,
    };
}

// 着色器接口变量的类型是整数（或整数的向量）：跨阶段传的 WGSL 要 @interpolate(flat)
fn is_int_io(t: *const Type) bool {
    return switch (t.data) {
        .int => true,
        .vector => |v| v.elem.data == .int,
        else => false,
    };
}

fn has_buffer_param(f: *hir.Function) bool {
    for p in f.params {
        if (p.ty.data == .gpu_buffer) return true;
    }
    return false;
}

fn fn_name_of(g: *Gen, f: *hir.Function) []const u8 {
    return g.fn_name(f);
}

fn std_text_has(hay: []const u8, needle: []const u8) bool {
    return hay.index_of(needle) != null;
}
