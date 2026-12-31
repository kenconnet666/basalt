//*
光线查询（std.gpu 的 trace / blocked）：LLVM 的 SPIR-V 后端没有 VK_KHR_ray_query 的指令，这里在产物里补。

着色器里它们是两个外部函数（bs_ray_closest、bs_ray_any），后端照普通的外部函数出：一个只有参数、没有体的 OpFunction，
带 LinkageAttributes … Import。修整时把体写进去：加速结构是补的一个全局变量（描述符集 0，绑定号是调用的第一个实参——编译期的常量），
在里面建一个 OpTypeRayQueryKHR 的局部变量、起始、走一步（几何全当不透明的，一步走完）、取打中了什么。

- closest 给 vec4：离多远（没打中是 -1）、重心坐标 u v（各 16 位，低的是 u）、实例带的号（着色器表偏移那 24 位，光线查询用不着它、
  拿来带话）、三角形的号（实例的自定义号 + 图元号）；后三个是整数，按位放在浮点里；
- any 给 1 / 0：碰到头一个就停，看有没有挡着。

一个模块只能用一个绑定号：几处写得不一样就不补（外部函数留着，Vulkan 会拒收，编的时候由 spirv-val 那类工具看见）。
操作码、字数对着 spirv-as（Vulkan SDK 1.4.363）的产物核对过。
*//
import std.core.mem;
import std.core.collections.{HashMap, List};

const magic: u32 = 0x07230203;

fn head(op: u32, count: usize) u32 {
    return (count as u32) << 16 | op;
}

// 字符串的那几个字（小端、末尾补 0）是不是 text
fn text_is(w: []const u32, text: []const u8) bool {
    if (w.len != text.len / 4 + 1) return false;
    for x, i in w, [0..) {
        for k in [0 as usize .. 4) {
            const at = i * 4 + k;
            const want: u32 = if (at < text.len) text[at] else 0;
            if (x >> ((k * 8) as u5) & 0xff != want) return false;
        }
    }
    return true;
}

const extension = [_]u32{ 1599492179, 1599227979, 1601790322, 1919251825, 121 }; // "SPV_KHR_ray_query"

// 正在改的模块：找得到就用现成的，找不到攒到 made 里（放在头一个函数前面）
const Patch = struct {
    al: mem.Allocator,
    words: []const u32,
    first: usize, // 头一个函数在第几个字
    bound: u32,
    made: List(u32),

    fn fresh(self: *Patch) u32 {
        self.bound += 1;
        return self.bound - 1;
    }

    // 模块级的一条定义：op，结果的号在第 at 个操作数，别的操作数照 rest
    fn have(self: *Patch, op: u32, at: usize, rest: []const u32) u32 {
        for part in [2][]const u32{ self.words[5..self.first], self.made.items } {
            var i: usize = 0;
            while (i < part.len) {
                const n = (part[i] >> 16) as usize;
                if (n == 0 or i + n > part.len) break;
                if (part[i] & 0xffff == op and n == rest.len + 2) {
                    var same = true;
                    var k: usize = 0;
                    for x, j in part[i + 1 .. i + n], [0..) {
                        if (j == at) continue;
                        if (x != rest[k]) same = false;
                        k += 1;
                    }
                    if (same) return part[i + 1 + at];
                }
                i += n;
            }
        }
        const id = self.fresh();
        self.made.push(head(op, rest.len + 2));
        for x, j in rest, [0..) {
            if (j == at) self.made.push(id);
            self.made.push(x);
        }
        if (at >= rest.len) self.made.push(id);
        return id;
    }

    fn put(self: *Patch, out: *List(u32), op: u32, operands: []const u32) void {
        _ = self;
        out.push(head(op, operands.len + 1));
        out.append_slice(operands);
    }

    // 有结果的一条：类型、结果、别的；给出结果的号
    fn get(self: *Patch, out: *List(u32), op: u32, ty: u32, rest: []const u32) u32 {
        const id = self.fresh();
        out.push(head(op, rest.len + 3));
        out.push(ty);
        out.push(id);
        out.append_slice(rest);
        return id;
    }
};

/// 有 bs_ray_* 的外部函数就补上体；没有的原样拷一份
pub fn add_rays(a: mem.Allocator, bytes: []const u8) []u8 {
    if (bytes.len < 20 or bytes.len % 4 != 0 or mem.read(u32, bytes.ptr, .little) != magic)
        return mem.dupe(a, u8, bytes);
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const n = bytes.len / 4;
    const words = mem.alloc(al, u32, n);
    for *x, i in words, [0..) { x.* = mem.read(u32, bytes.ptr + 4 * i, .little); }
    // 哪几个函数是要补的（号 → 是不是 any）、常量的值、头一个函数在哪、绑定号
    var wanted: HashMap(u32, bool) = .{};
    var values: HashMap(u32, u32) = .{};
    var first = n;
    var slot: ?u32 = null;
    var at: usize = 5;
    while (at < n) {
        const count = (words[at] >> 16) as usize;
        if (count == 0 or at + count > n) return mem.dupe(a, u8, bytes);
        const w = words[at .. at + count];
        switch (w[0] & 0xffff) {
            71 => if (count > 5 and w[2] == 41 and w[count - 1] == 1) { // 修饰：外部的名字
                const name = w[3 .. count - 1];
                if (text_is(name, "bs_ray_closest")) wanted.put(al, w[1], false);
                if (text_is(name, "bs_ray_any")) wanted.put(al, w[1], true);
            },
            43 => if (count == 4) values.put(al, w[2], w[3]),
            54 => first = #min(first, at),
            57 => if (count > 4 and wanted.contains(w[3])) { // 调用：第一个实参是绑定号
                const v = values.get(w[4]) ?? return mem.dupe(a, u8, bytes);
                if (slot != null and slot != v) return mem.dupe(a, u8, bytes);
                slot = v;
            },
            else => {}
        }
        at += count;
    }
    if (wanted.len() == 0) return mem.dupe(a, u8, bytes);
    var p = Patch{ .al, .words, .first, .bound = words[3], .made = List(u32).init(al) };
    const t_float = p.have(22, 0, &.{32});
    const t_uint = p.have(21, 0, &.{ 32, 0 });
    const t_bool = p.have(20, 0, &.{});
    const t_v2 = p.have(23, 0, &.{ t_float, 2 });
    const t_v3 = p.have(23, 0, &.{ t_float, 3 });
    const t_v4 = p.have(23, 0, &.{ t_float, 4 });
    const t_as = p.have(5341, 0, &.{});
    const p_as = p.have(32, 0, &.{ 0, t_as });
    const t_rq = p.have(4472, 0, &.{});
    const p_rq = p.have(32, 0, &.{ 7, t_rq });
    const one = p.have(43, 1, &.{ t_uint, 1 });
    const five = p.have(43, 1, &.{ t_uint, 5 }); // 不透明 + 碰到头一个就停
    const mask = p.have(43, 1, &.{ t_uint, 255 });
    const f_zero = p.have(43, 1, &.{ t_float, 0 });
    const f_one = p.have(43, 1, &.{ t_float, 0x3f800000 });
    const f_none = p.have(43, 1, &.{ t_float, 0xbf800000 });
    const f_half = p.have(43, 1, &.{ t_float, 0x3f000000 });
    const f_most = p.have(43, 1, &.{ t_float, 0x477fff00 }); // 65535
    const sixteen = p.have(43, 1, &.{ t_uint, 16 });
    const world = p.fresh();
    p.made.append_slice(&.{ head(59, 4), p_as, world, 0 });

    // 重抄一遍：能力、扩展、入口的接口、修饰、补的定义、函数体
    var out = List(u32).init(al);
    out.append_slice(words[0..5]);
    var decorated = false;
    var extended = false;
    at = 5;
    while (at < n) {
        const count = (words[at] >> 16) as usize;
        const w = words[at .. at + count];
        const op = w[0] & 0xffff;
        at += count;
        if (!extended and op != 17) { // 能力写完了
            out.append_slice(&.{ head(17, 2), 4472 });
            out.push(head(10, extension.len + 1));
            out.append_slice(&extension);
            extended = true;
        }
        if (at - count == first) out.append_slice(p.made.items);
        if (op == 15) { // 入口：接口里加上它（没用到的由 trim_interfaces 去掉）
            out.push(head(15, count + 1));
            out.append_slice(w[1..]);
            out.push(world);
            continue;
        }
        if (op == 71 and !decorated) {
            out.append_slice(&.{ head(71, 4), world, 34, 0, head(71, 4), world, 33, slot ?? 0 });
            decorated = true;
        }
        if (op == 71 and w[2] == 41 and wanted.contains(w[1])) continue; // 不再是外部的
        if (op != 54 or !wanted.contains(w[2])) {
            out.append_slice(w);
            continue;
        }
        // 没有体的函数：参数照抄，在 OpFunctionEnd 前面写体
        const any = wanted.get(w[2]).!;
        out.append_slice(w);
        var args: [9]u32 = #splat([9]u32, 0);
        var k: usize = 0;
        while (at < n and words[at] & 0xffff == 55) : (at += (words[at] >> 16) as usize) {
            if (k < args.len) args[k] = words[at + 2];
            k += 1;
            out.append_slice(words[at .. at + ((words[at] >> 16) as usize)]);
        }
        const o = &out;
        p.put(o, 248, &.{p.fresh()});
        const query = p.get(o, 59, p_rq, &.{7});
        const from = p.get(o, 80, t_v3, &.{ args[1], args[2], args[3] });
        const way = p.get(o, 80, t_v3, &.{ args[5], args[6], args[7] });
        const scene = p.get(o, 61, t_as, &.{world});
        p.put(o, 4473, &.{ query, scene, if (any) five else one, mask, from, args[4], way, args[8] });
        _ = p.get(o, 4477, t_bool, &.{query});
        const kind = p.get(o, 4479, t_uint, &.{ query, one });
        const hit = p.get(o, 170, t_bool, &.{ kind, one });
        if (any) {
            p.put(o, 254, &.{p.get(o, 169, t_float, &.{ hit, f_one, f_zero })});
            continue;
        }
        const yes = p.fresh();
        const done = p.fresh();
        const no = p.fresh();
        p.put(o, 247, &.{ done, 0 });
        p.put(o, 250, &.{ hit, yes, no });
        p.put(o, 248, &.{yes});
        const t = p.get(o, 6018, t_float, &.{ query, one });
        const uv = p.get(o, 6024, t_v2, &.{ query, one });
        const which = p.get(o, 6023, t_uint, &.{ query, one });
        const base = p.get(o, 6019, t_uint, &.{ query, one });
        const id = p.get(o, 124, t_float, &.{p.get(o, 128, t_uint, &.{ base, which })});
        var half: [2]u32 = undefined; // 0～1 → 0～65535
        for *x, i in &half, [0 as u32 ..) {
            const wide = p.get(o, 133, t_float, &.{ p.get(o, 81, t_float, &.{ uv, i }), f_most });
            x.* = p.get(o, 109, t_uint, &.{p.get(o, 129, t_float, &.{ wide, f_half })});
        }
        const high = p.get(o, 196, t_uint, &.{ half[1], sixteen });
        const both = p.get(o, 124, t_float, &.{p.get(o, 197, t_uint, &.{ half[0], high })});
        const tag = p.get(o, 124, t_float, &.{p.get(o, 6021, t_uint, &.{ query, one })});
        const got = p.get(o, 80, t_v4, &.{ t, both, tag, id });
        p.put(o, 249, &.{done});
        p.put(o, 248, &.{no});
        const miss = p.get(o, 80, t_v4, &.{ f_none, f_zero, f_zero, f_zero });
        p.put(o, 249, &.{done});
        p.put(o, 248, &.{done});
        p.put(o, 254, &.{p.get(o, 245, t_v4, &.{ got, yes, miss, no })});
    }
    out.items[3] = p.bound;
    const result = mem.alloc(a, u8, out.items.len * 4);
    for x, i in out.items, [0..) { mem.write(u32, result.ptr + 4 * i, x, .little); }
    return result;
}
