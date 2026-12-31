//*
SPIR-V 产物的修整（GPU 的模块出完 .spv 以后，driver/build/codegen.bsl 的 gpu_link 调 tidy）：五遍，各修 LLVM 23 的 SPIR-V 后端的一处。

一、入口的接口（trim_interfaces）。

LLVM 23 的 SPIR-V 后端把模块里所有的全局变量列进每个入口的接口（SPIRVAsmPrinter::outputEntryPoints），Vulkan 却要求一个入口
至多用一个 push constant 的块（VUID-StandaloneSpirv-OpVariable-06673）：一个模块里几个计算核各有各的块时，每个入口都“有几个”。
这里照 spirv-opt 的 --remove-unused-interface-variables：每个入口的接口只留它的调用树里用到的全局变量（自己写的，没带 spirv-opt）。

二、取成员的下标（narrow_indices）。下标和循环变量在优化时就按 32 位算（target.short_indices），剩下的是 LLVM 总写成 i64 的那些
（结构体第几个成员、向量第几个分量），后端照搬成 64 位的常量，模块于是声明 Int64 的能力
——Vulkan 要设备开 shaderInt64 才收（校验层报 VUID-VkShaderModuleCreateInfo-pCode-08740；手机的显卡常常没有）。
OpAccessChain / OpInBoundsAccessChain 的下标是 64 位的整数常量时换成一样值的 32 位常量（没有就补一个），换下来没人用的由下一遍收掉。
下标不是常量、是从窄的整数扩成 64 位的（OpUConvert / OpSConvert：函数里一个数组按算出来的下标取），直接用扩之前的那个值；
扩的那条指令没人用了也由下一遍收掉。写 / 读向量的第几个分量（OpVectorInsertDynamic / OpVectorExtractDynamic）的下标一样换。
两支里各写一个分量（if (…) v.x = a; else v.y = a;）被优化器并成一次写、下标是 64 位常量的 OpPhi / OpSelect：这个值只当下标用的，
连它一起换成 32 位的（index_picks）。别的不动（那是真用了 64 位的整数）。

三、没人用的定义（drop_unused）。着色器资源的名字（llvm.spv.resource.handlefrombinding 的最后一个参数，一个 i8 的字符串，后端要它在）
出完以后留成函数里一个没人碰的局部变量，模块于是声明 Int8 的能力——Vulkan 要设备开 shaderInt8 才收（校验层报 VUID-VkShaderModuleCreateInfo-pCode-08740）。
这里把没人读写的局部变量、结果没人用的整数变宽 / 变窄、由此没人引用的常量和类型一层层删掉，再去掉用不到的整数、浮点宽度的能力声明（Int8 / Int16 / Int64 / Float16 / Float64）。

四、对外的名字（drop_linkage）。后端自己补的辅助函数是“对外可见”的——比如循环移位（llvm.fshl / fshr，优化器从
(x << 16) | (x >> 16) 认出来的）SPIR-V 没有对应的指令，后端补一个函数 spirv.llvm_fshl_i32（SPIRVPrepareFunctions 的 lowerFunnelShifts，
建的时候给的 ExternalLinkage），出成 OpDecorate … LinkageAttributes … Export，模块于是声明 Linkage 的能力，Vulkan 不收
（着色器的模块没有“对外”这回事，入口靠 OpEntryPoint）。这里把 Export 的修饰删掉；删完没有别的 LinkageAttributes（Import 的不动：那是真缺
一个函数体）就连 Linkage 的能力一起去掉。

五、不许合并的浮点运算（mark_exact）。@float_mode(.strict) 里的加减乘除要 NoContraction 的装饰，后端不肯出，ops.bsl 标成
Invariant 的在这里换过来。

都按字解析（SPIR-V 规范第 2.3 节：5 个字的头，每条指令第一个字是“字数 << 16 | 操作码”）；认不得的形状原样返回。
*//

import std.core.mem;
import .ops.{stand_in};
import std.core.collections.{List, HashMap, Set};

const magic: u32 = 0x07230203;
const op_entry_point: u32 = 15;
const op_function: u32 = 54;
const op_function_end: u32 = 56;
const op_function_call: u32 = 57;
const op_variable: u32 = 59;
const no_contraction: u32 = 42;

/// 都做。修整过的字节从 a 分配，调用的人放；不像 SPIR-V 的原样拷一份
pub fn tidy(a: mem.Allocator, bytes: []const u8) []u8 {
    const zero = add_rays(a, bytes); // 光线查询：rays.bsl
    defer mem.free(a, zero);
    const one = trim_interfaces(a, zero);
    defer mem.free(a, one);
    const two = narrow_indices(a, one);
    defer mem.free(a, two);
    const three = drop_linkage(a, two);
    defer mem.free(a, three);
    mark_exact(three);
    return drop_unused(a, three);
}

// 标着 Invariant 的都是 ops.bsl 放的：换成 NoContraction（文件头第五条），就地改
fn mark_exact(bytes: []u8) void {
    if (bytes.len < 20 or bytes.len % 4 != 0 or mem.read(u32, bytes.ptr, .little) != magic) return;
    var at: usize = 5;
    while (at < bytes.len / 4) {
        const head = mem.read(u32, bytes.ptr + 4 * at, .little);
        const count = (head >> 16) as usize;
        if (count == 0) return;
        if (head & 0xFFFF == 71 and count == 3 and mem.read(u32, bytes.ptr + 4 * at + 8, .little) == stand_in)
            mem.write(u32, bytes.ptr + 4 * at + 8, no_contraction, .little);
        at += count;
    }
}

// 对外的名字去掉（文件头第四条）
pub fn drop_linkage(a: mem.Allocator, bytes: []const u8) []u8 {
    const out = mem.dupe(a, u8, bytes);
    if (bytes.len < 20 or bytes.len % 4 != 0 or mem.read(u32, bytes.ptr, .little) != magic) return out;
    const n = bytes.len / 4;
    // 先看一遍：有没有 Import 的（有就不能去掉能力）
    var imported = false;
    var at: usize = 5;
    while (at < n) {
        const head = mem.read(u32, bytes.ptr + 4 * at, .little);
        const count = (head >> 16) as usize;
        if (count == 0 or at + count > n) return out;
        if (linkage_of(bytes, at, count)) |kind| imported = imported or kind != 0;
        at += count;
    }
    // 再抄一遍：Export 的修饰不抄；没有 Import 的时候 Linkage 的能力也不抄
    var to: usize = 5;
    at = 5;
    while (at < n) {
        const head = mem.read(u32, bytes.ptr + 4 * at, .little);
        const count = (head >> 16) as usize;
        const exported = if (linkage_of(bytes, at, count)) |kind| kind == 0 else false;
        const capability = head & 0xFFFF == 17 and count == 2 and mem.read(u32, bytes.ptr + 4 * at + 4, .little) == 5;
        if (!exported and !(capability and !imported)) {
            mem.copy(out[4 * to .. 4 * (to + count)], bytes[4 * at .. 4 * (at + count)]);
            to += count;
        }
        at += count;
    }
    return mem.realloc(a, out, 4 * to);
}

// 这条指令是 OpDecorate … LinkageAttributes 的话，它的种类（最后一个字：0 Export、1 Import、2 LinkOnceODR）
fn linkage_of(bytes: []const u8, at: usize, count: usize) ?u32 {
    if (mem.read(u32, bytes.ptr + 4 * at, .little) & 0xFFFF != 71 or count < 5) return null;
    if (mem.read(u32, bytes.ptr + 4 * at + 8, .little) != 41) return null;
    return mem.read(u32, bytes.ptr + 4 * (at + count - 1), .little);
}

// 修整过的字节（从 a 分配，调用的人放）；不像 SPIR-V 的原样拷一份
pub fn trim_interfaces(a: mem.Allocator, bytes: []const u8) []u8 {
    if (bytes.len < 20 or bytes.len % 4 != 0) return mem.dupe(a, u8, bytes);
    const n = bytes.len / 4;
    const words = mem.alloc(a, u32, n);
    defer mem.free(a, words);
    for i in [0..n) { words[i] = mem.read(u32, bytes.ptr + 4 * i, .little); }
    if (words[0] != magic) return mem.dupe(a, u8, bytes);

    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    // 第一遍：模块级的变量、每个函数直接用到的变量和调到的函数
    var globals: Set(u32) = .{};
    defer globals.deinit(al);
    var uses: HashMap(u32, *Set(u32)) = .{}; // 函数 → 用到的变量（集合在区域里，跟着它放）
    defer uses.deinit(al);
    var calls: HashMap(u32, *Set(u32)) = .{}; // 函数 → 调到的函数
    defer calls.deinit(al);
    var func: ?u32 = null;
    var at: usize = 5;
    while (at < n) {
        const count = (words[at] >> 16) as usize;
        const op = words[at] & 0xFFFF;
        if (count == 0 or at + count > n) return mem.dupe(a, u8, bytes);
        const w = words[at .. at + count];
        if (op == op_function and count >= 3) {
            func = w[2];
            uses.put(al, w[2], new_set(al));
            calls.put(al, w[2], new_set(al));
        } else if (op == op_function_end) {
            func = null;
        } else if (func) |f| {
            if (op == op_function_call and count >= 4) _ = calls.get(f).!.put(al, w[3]);
            for id in ids(op, w) {
                if (globals.contains(id)) _ = uses.get(f).!.put(al, id);
            }
        } else if (op == op_variable and count >= 4) {
            globals.put(al, w[2]);
        }
        at += count;
    }
    // 第二遍：改写入口的接口，别的照拷
    var out = List(u32).init(a);
    defer out.deinit();
    out.append_slice(words[0..5]);
    at = 5;
    while (at < n) {
        const count = (words[at] >> 16) as usize;
        const w = words[at .. at + count];
        if (words[at] & 0xFFFF != op_entry_point or count < 4) {
            out.append_slice(w);
            at += count;
            continue;
        }
        // OpEntryPoint 执行模型 入口 名字（以 0 结尾、补到整字）接口……
        var name_end: usize = 3;
        while (name_end < count and (w[name_end] >> 24) != 0) name_end += 1;
        name_end += 1; // 带 0 的那个字
        if (name_end > count) {
            out.append_slice(w);
            at += count;
            continue;
        }
        var reach = reachable_uses(al, w[2], &uses, &calls);
        const start = out.items.len;
        out.append_slice(w[0..name_end]);
        for id in w[name_end..] {
            if (!globals.contains(id) or reach.contains(id)) (out.push(id));
        }
        const len = out.items.len - start;
        out.items[start] = ((len as u32) << 16) | op_entry_point;
        at += count;
        reach.deinit(al);
    }
    const result = mem.alloc(a, u8, out.items.len * 4);
    for x, i in out.items, [0..) { mem.write(u32, result.ptr + 4 * i, x, .little); }
    return result;
}

fn new_set(al: mem.Allocator) *Set(u32) {
    const s = mem.create(al, Set(u32));
    s.* = .{};
    return s;
}

// 入口的调用树里用到的变量
fn reachable_uses(
    al: mem.Allocator, entry: u32, uses: *HashMap(u32, *Set(u32)), calls: *HashMap(u32, *Set(u32))
) Set(u32) {
    var out: Set(u32) = .{};
    var seen: Set(u32) = .{};
    var todo = List(u32).init(al);
    todo.push(entry);
    while (todo.pop()) |f| {
        if (!seen.put(al, f)) continue;
        if (uses.get(f)) |u| {
            var it = u.iter();
            while (it.next()) |id| _ = out.put(al, id);
        }
        if (calls.get(f)) |cs| {
            var it = cs.iter();
            while (it.next()) |g| (todo.push(g));
        }
    }
    todo.deinit();
    seen.deinit(al);
    return out;
}

// 函数体里一条指令的操作数中可能是 id 的那些字：带字面量操作数的几种只取 id 的位置（字面量可能碰巧等于某个变量的 id），
// 别的取第一个字以后的全部（结果类型、结果的 id 不会是变量）
fn ids(op: u32, w: []const u32) []const u32 {
    const n = w.len;
    return switch (op) {
        61 => w[#min(3, n)..#min(4, n)], // OpLoad：指针（后面是内存操作数）
        62, 63 => w[#min(1, n)..#min(3, n)], // OpStore、OpCopyMemory
        64 => w[#min(1, n)..#min(4, n)], // OpCopyMemorySized
        12 => w[#min(5, n)..], // OpExtInst：第 4 个字是扩展指令的编号
        79 => w[#min(3, n)..#min(5, n)], // OpVectorShuffle：后面是分量的下标
        81 => w[#min(3, n)..#min(4, n)], // OpCompositeExtract：后面是下标
        82 => w[#min(3, n)..#min(5, n)], // OpCompositeInsert
        246 => w[#min(1, n)..#min(3, n)], // OpLoopMerge
        247 => w[#min(1, n)..#min(2, n)], // OpSelectionMerge
        250 => w[#min(1, n)..#min(4, n)], // OpBranchConditional：后面是分支的权重
        251 => w[#min(1, n)..#min(3, n)], // OpSwitch：后面是字面量和标签
        8, 317 => w[0..0], // OpLine、OpNoLine
        else => w[#min(1, n)..],
    };
}

// 取成员的下标换成 32 位的常量（文件头第二条）
pub fn narrow_indices(a: mem.Allocator, bytes: []const u8) []u8 {
    if (bytes.len < 20 or bytes.len % 4 != 0) return mem.dupe(a, u8, bytes);
    const n = bytes.len / 4;
    const words = mem.alloc(a, u32, n);
    defer mem.free(a, words);
    for i in [0..n) { words[i] = mem.read(u32, bytes.ptr + 4 * i, .little); }
    if (words[0] != magic) return mem.dupe(a, u8, bytes);

    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    // 第一遍：64 位的整数类型、它们的常量（值在 31 位里放得下的），现成的 32 位无符号常量，第一个函数在哪
    var wide: Set(u32) = .{};
    defer wide.deinit(al);
    var small: HashMap(u32, u32) = .{}; // 64 位的常量 → 它的值
    defer small.deinit(al);
    var have: HashMap(u32, u32) = .{}; // 值 → 32 位的常量
    defer have.deinit(al);
    var uint: ?u32 = null;
    var first_function = n;
    var at: usize = 5;
    while (at < n) {
        const count = (words[at] >> 16) as usize;
        const op = words[at] & 0xFFFF;
        if (count == 0 or at + count > n) return mem.dupe(a, u8, bytes);
        const w = words[at .. at + count];
        if (op == op_function) {
            first_function = at;
            break;
        }
        if (op == 21 and count == 4) { // OpTypeInt 宽度 有没有符号
            if (w[2] == 64) _ = wide.put(al, w[1]);
            if (w[2] == 32 and w[3] == 0 and uint == null) uint = w[1];
        } else if (op == 43 and count == 5 and wide.contains(w[1])) { // OpConstant 类型 结果 低 高
            if (w[4] == 0 and w[3] < 0x8000_0000) small.put(al, w[2], w[3]);
        } else if (op == 43 and count == 4) {
            if (w[1] == uint and !have.contains(w[3])) have.put(al, w[3], w[2]);
        }
        at += count;
    }
    if (wide.len() == 0) return mem.dupe(a, u8, bytes);
    var picks = index_picks(al, words[first_function..], &wide, &small);
    defer picks.deinit(al);
    // 第二遍：函数体里换下标；要补的类型和常量先攒着
    var widened: HashMap(u32, u32) = .{}; // 扩成 64 位的结果 → 扩之前的那个值
    defer widened.deinit(al);
    var bound = words[3];
    var added = List(u32).init(al);
    defer added.deinit();
    var changed = false;
    at = first_function;
    while (at < n) {
        const count = (words[at] >> 16) as usize;
        const op = words[at] & 0xFFFF;
        if (count == 0 or at + count > n) return mem.dupe(a, u8, bytes);
        if ((op == 113 or op == 114) and count == 4 and wide.contains(words[at + 1])) // OpUConvert、OpSConvert：类型 结果 值
            widened.put(al, words[at + 2], words[at + 3]);
        const pick = op == 245 or op == 169;
        if (pick and count > 2 and picks.contains(words[at + 2])) {
            if (uint == null) {
                uint = bound;
                bound += 1;
                added.append_slice(&.{ (4 << 16) | 21, uint, 32, 0 });
            }
            words[at + 1] = uint;
            changed = true;
        }
        if (index_from(op, pick and picks.contains(words[at + 2]))) |from| {
            for *x, k in words[#min(at + from, at + count) .. at + count], [0..) {
                if (op == 245 and k % 2 != 0) continue; // OpPhi：值、从哪个块来，一对一对的
                if (widened.get(x.*)) |narrow| {
                    x.* = narrow;
                    changed = true;
                    continue;
                }
                const value = small.get(x.*) ?? continue;
                if (uint == null) { // 模块里没有 32 位无符号的类型：补一个
                    uint = bound;
                    bound += 1;
                    added.append_slice(&.{ (4 << 16) | 21, uint, 32, 0 });
                }
                if (!have.contains(value)) {
                    added.append_slice(&.{ (4 << 16) | 43, uint, bound, value });
                    have.put(al, value, bound);
                    bound += 1;
                }
                x.* = have.get(value).!;
                changed = true;
            }
        }
        at += count;
    }
    if (!changed) return mem.dupe(a, u8, bytes);
    // 补的定义放在第一个函数前面（模块级的那一段的最后）
    const result = mem.alloc(a, u8, (n + added.items.len) * 4);
    var to: usize = 0;
    for i in [0..first_function) {
        mem.write(u32, result.ptr + 4 * to, if (i == 3) bound else words[i], .little);
        to += 1;
    }
    for x in added.items {
        mem.write(u32, result.ptr + 4 * to, x, .little);
        to += 1;
    }
    for i in [first_function..n) {
        mem.write(u32, result.ptr + 4 * to, words[i], .little);
        to += 1;
    }
    return result;
}

// 这条指令从第几个字起是下标（pick：是 index_picks 找出来的 OpPhi / OpSelect）
fn index_from(op: u32, pick: bool) ?usize {
    return switch (op) {
        65, 66, 77 => 4, // OpAccessChain、OpInBoundsAccessChain、OpVectorExtractDynamic：类型 结果 底下的 下标……
        78 => 5, // OpVectorInsertDynamic：类型 结果 向量 分量 下标
        245 => if (pick) 3 else null, // OpPhi：类型 结果 （值 块）……
        169 => if (pick) 4 else null, // OpSelect：类型 结果 条件 值 值
        else => null,
    };
}

// 函数体里那些 64 位的 OpPhi / OpSelect：几个值都是小常量（或者又是这样的一个），结果只当下标用。
// 先把像的都收进来，再把不合的一个个剔掉，剔到不变为止
fn index_picks(al: mem.Allocator, words: []const u32, wide: *const Set(u32), small: *const HashMap(u32, u32)) Set(u32) {
    var out: Set(u32) = .{};
    var it = instructions(words);
    while (it.next()) |w| {
        const op = w[0] & 0xFFFF;
        if ((op == 245 or op == 169) and w.len > 4 and wide.contains(w[1])) _ = out.put(al, w[2]);
    }
    var again = out.len() != 0;
    while (again) {
        again = false;
        it = instructions(words);
        while (it.next()) |w| {
            const op = w[0] & 0xFFFF;
            const mine = (op == 245 or op == 169) and w.len > 4 and out.contains(w[2]);
            const from = index_from(op, mine) ?? w.len;
            for x, k in w[#min(1, w.len)..], [1 as usize ..) {
                const index = k >= from and !(op == 245 and (k - from) % 2 != 0);
                if (mine and index and !small.contains(x) and !out.contains(x)) {
                    again = out.remove(w[2]) or again;
                    break;
                }
                if (!index and !(mine and k == 2) and out.contains(x)) again = out.remove(x) or again;
            }
        }
    }
    return out;
}

// 一条条指令（第一个字是“字数 << 16 | 操作码”）；坏的地方停下
const Instructions = struct {
    words: []const u32,
    at: usize = 0,

    fn next(self: *Instructions) ?[]const u32 {
        if (self.at >= self.words.len) return null;
        const count = (self.words[self.at] >> 16) as usize;
        if (count == 0 or self.at + count > self.words.len) return null;
        self.at += count;
        return self.words[self.at - count .. self.at];
    }
};

fn instructions(words: []const u32) Instructions {
    return .{ .words };
}

// 没人用的定义删掉（文件头第三条）
pub fn drop_unused(a: mem.Allocator, bytes: []const u8) []u8 {
    if (bytes.len < 20 or bytes.len % 4 != 0) return mem.dupe(a, u8, bytes);
    const n = bytes.len / 4;
    const words = mem.alloc(a, u32, n);
    defer mem.free(a, words);
    for i in [0..n) { words[i] = mem.read(u32, bytes.ptr + 4 * i, .little); }
    if (words[0] != magic) return mem.dupe(a, u8, bytes);

    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    // 第一遍：能删的定义各在哪条指令上，每个 id 被引用几次
    var defs: HashMap(u32, usize) = .{};
    defer defs.deinit(al);
    var refs: HashMap(u32, u32) = .{};
    defer refs.deinit(al);
    var used = List(u32).init(al);
    defer used.deinit();
    var body = false;
    var at: usize = 5;
    while (at < n) {
        const count = (words[at] >> 16) as usize;
        const op = words[at] & 0xFFFF;
        if (count == 0 or at + count > n) return mem.dupe(a, u8, bytes);
        const w = words[at .. at + count];
        if (op == op_function) body = true;
        if (removable(op, w, body)) |id| defs.put(al, id, at);
        refs_of(op, w, body, &used);
        for id in used.items { refs.get_or_put(al, id, 0).* += 1; }
        if (op == op_function_end) body = false;
        at += count;
    }
    // 没人引用的删掉；它引用的少一次，少到零的接着删
    var gone: Set(u32) = .{};
    defer gone.deinit(al);
    var todo = List(u32).init(al);
    defer todo.deinit();
    var it = defs.iter();
    while (it.next()) |e| {
        if ((refs.get(e.key) ?? 0) == 0) (todo.push(e.key));
    }
    while (todo.pop()) |id| {
        if (!gone.put(al, id)) continue;
        const from = defs.get(id).!;
        const w = words[from .. from + (words[from] >> 16) as usize];
        const op = w[0] & 0xFFFF;
        refs_of(op, w, op == op_variable, &used); // 能删的里只有局部变量在函数体里
        for x in used.items {
            const left = (refs.get(x) ?? 1) - 1;
            refs.put(al, x, left);
            if (left == 0 and defs.contains(x)) (todo.push(x));
        }
    }
    if (gone.len() == 0) return mem.dupe(a, u8, bytes);
    // 剩下的整数、浮点类型有哪些宽度：用不到的宽度，能力的声明也去掉
    var int_bits: [65]bool = undefined;
    var float_bits: [65]bool = undefined;
    for *b in &int_bits { b.* = false; }
    for *b in &float_bits { b.* = false; }
    at = 5;
    while (at < n) {
        const count = (words[at] >> 16) as usize;
        const op = words[at] & 0xFFFF;
        if ((op == 21 or op == 22) and count >= 3 and words[at + 2] <= 64 and !gone.contains(words[at + 1])) {
            if (op == 21) int_bits[words[at + 2]] = true else float_bits[words[at + 2]] = true;
        }
        at += count;
    }
    // 第二遍：照拷，跳过删掉的定义、指着它们的名字和修饰、用不到的能力
    var out = List(u32).init(a);
    defer out.deinit();
    out.append_slice(words[0..5]);
    body = false;
    at = 5;
    while (at < n) {
        const count = (words[at] >> 16) as usize;
        const op = words[at] & 0xFFFF;
        const w = words[at .. at + count];
        at += count;
        if (op == op_function) body = true;
        if (op == op_function_end) body = false;
        if (removable(op, w, body or op == op_function_end)) |id| {
            if (gone.contains(id)) continue;
        }
        // OpName、OpMemberName、OpDecorate、OpMemberDecorate：第一个操作数是说的那个 id
        if ((op == 5 or op == 6 or op == 71 or op == 72) and count >= 2 and gone.contains(w[1])) continue;
        if (op == 17 and count >= 2) { // OpCapability
            const needed = switch (w[1]) {
                39 => int_bits[8], // Int8
                22 => int_bits[16], // Int16
                11 => int_bits[64], // Int64
                9 => float_bits[16], // Float16
                10 => float_bits[64], // Float64
                else => true,
            };
            if (!needed) continue;
        }
        out.append_slice(w);
    }
    const result = mem.alloc(a, u8, out.items.len * 4);
    for x, i in out.items, [0..) { mem.write(u32, result.ptr + 4 * i, x, .little); }
    return result;
}

// 这条指令定义的 id，要是它属于“没人用就能删”的那几种：函数里的局部变量；模块级的整数 / 浮点 / 向量 / 数组 / 指针类型和常量
fn removable(op: u32, w: []const u32, body: bool) ?u32 {
    // 函数体里：局部变量；整数变宽 / 变窄的那两条（OpUConvert、OpSConvert：没有别的作用，结果没人用就是白算）
    if (body) return if ((op == op_variable or op == 113 or op == 114) and w.len >= 4) w[2] else null;
    return switch (op) {
        21, 22, 23, 28, 32 => if (w.len >= 2) w[1] else null, // OpTypeInt、Float、Vector、Array、Pointer
        43, 44, 46 => if (w.len >= 3) w[2] else null, // OpConstant、OpConstantComposite、OpConstantNull
        else => null,
    };
}

// 一条指令引用到的 id：不算它自己定义的那个、不算字面量、不算名字和修饰（它们跟着被说的那个 id 走）。
// 模块级认得的照格式取；函数体里的照 ids() 取，外加结果的类型（多算了字面量碰巧相等的 id，只会少删）
fn refs_of(op: u32, w: []const u32, body: bool, out: *List(u32)) void {
    out.clear();
    const n = w.len;
    switch (op) {
        3, 4, 5, 6, 7, 8, 10, 11, 14, 17, 71, 72, 317, 330 => {}, // 来源、名字、扩展、能力、修饰
        19, 20, 21, 22, 26, 31, 56, 248 => {}, // 没有 id 操作数的类型、OpFunctionEnd、OpLabel
        23, 24, 25, 27, 29 => if (n > 2) (out.push(w[2])), // OpTypeVector、Matrix、Image、SampledImage、RuntimeArray：元素的类型
        28 => out.append_slice(w[#min(2, n)..#min(4, n)]), // OpTypeArray：元素、长度
        30, 33 => out.append_slice(w[#min(2, n)..]), // OpTypeStruct、OpTypeFunction
        32 => if (n > 3) (out.push(w[3])), // OpTypePointer：前面是存储类
        1, 41, 42, 43, 46, 55 => if (n > 1) (out.push(w[1])), // OpUndef、常量、OpFunctionParameter：类型（后面是字面量）
        44 => { // OpConstantComposite：类型、各个成员
            if (n > 1) (out.push(w[1]));
            out.append_slice(w[#min(3, n)..]);
        },
        op_variable => { // 类型、初值（中间是存储类）
            if (n > 1) (out.push(w[1]));
            if (n > 4) (out.push(w[4]));
        },
        op_function => { // 返回的类型、函数的类型（中间是它自己和函数控制）
            if (n > 1) (out.push(w[1]));
            if (n > 4) (out.push(w[4]));
        },
        113, 114 => { // OpUConvert、OpSConvert：类型、值（中间是它自己）
            if (n > 1) (out.push(w[1]));
            if (n > 3) (out.push(w[3]));
        },
        16 => if (n > 1) (out.push(w[1])), // OpExecutionMode：入口
        op_entry_point => { // 入口的函数、名字后面的接口
            if (n > 2) (out.push(w[2]));
            var name_end: usize = 3;
            while (name_end < n and (w[name_end] >> 24) != 0) name_end += 1;
            out.append_slice(w[#min(name_end + 1, n)..]);
        },
        else => {
            if (!body) return out.append_slice(w[#min(1, n)..]); // 模块级别的认不得：都当引用
            out.append_slice(ids(op, w));
            // ids() 里单列的那几种不带结果的类型：补上
            if ((op == 61 or op == 12 or op == 79 or op == 81 or op == 82) and n > 1) (out.push(w[1]));
        },
    }
}

// ---------------------------------------------------------------- 测试

import std.core.testing;

// 手拼的小模块：两个入口各读一个 push constant 的变量（id 10、11），一个 Input 的变量（id 12）两个都读；
// 入口 1 经调用（函数 3）读变量 10，入口 2 直接读 11
test "SPIR-V：入口的接口只留调用树里用到的变量" {
    const a = testing.allocator();
    const words = [_]u32{
        magic, 0x00010600, 0, 20, 0,
        (6 << 16) | op_entry_point, 5, 1, 0x00000061, 10, 11, // GLCompute %1 "a" %10 %11（名字一个字："a\0\0\0"）
        (7 << 16) | op_entry_point, 5, 2, 0x00000062, 10, 11, 12, // GLCompute %2 "b" %10 %11 %12
        (4 << 16) | op_variable, 7, 10, 9, // 两个 PushConstant（9）、一个 Input（1）
        (4 << 16) | op_variable, 7, 11, 9,
        (4 << 16) | op_variable, 8, 12, 1,
        (5 << 16) | op_function, 6, 3, 0, 4, // 函数 3：读 %10
        (4 << 16) | 61, 13, 14, 10,
        (1 << 16) | op_function_end,
        (5 << 16) | op_function, 6, 1, 0, 4, // 入口 1：调 3、读 %12
        (4 << 16) | op_function_call, 6, 15, 3,
        (4 << 16) | 61, 13, 16, 12,
        (1 << 16) | op_function_end,
        (5 << 16) | op_function, 6, 2, 0, 4, // 入口 2：读 %11；Aligned 10 的字面量不算用了 %10
        (6 << 16) | 61, 13, 17, 11, 2, 10,
        (1 << 16) | op_function_end,
    };
    var bytes: [words.len * 4]u8 = undefined;
    for x, i in words, [0..) { mem.write(u32, bytes[4 * i ..].ptr, x, .little); }
    const out = trim_interfaces(a, &bytes);
    defer mem.free(a, out);
    var got: [words.len]u32 = undefined;
    for i in [0 .. out.len / 4) { got[i] = mem.read(u32, out[4 * i ..].ptr, .little); }
    // 入口 1：%10（经函数 3；它读的 %12 本来就没列，不加）；入口 2：%11（Aligned 10 不算）
    try #expect(got[5] == ((5 << 16) | op_entry_point) and got[9] == 10);
    try #expect(got[10] == ((5 << 16) | op_entry_point) and got[14] == 11);
    try #expect(out.len == bytes.len - 3 * 4);
    // 不是 SPIR-V 的原样
    const junk = trim_interfaces(a, "not spir-v at all");
    defer mem.free(a, junk);
    try #expect(junk == "not spir-v at all");
}

// 手拼的小模块：函数里一个没人碰的局部变量（i8 数组，带初值），和一个真在用的 u32 的变量
test "SPIR-V：没人用的局部变量连它的常量、类型一起删，Int8 的能力跟着去掉" {
    const a = testing.allocator();
    const words = [_]u32{
        magic, 0x00010600, 0, 40, 0,
        (2 << 16) | 17, 1, // OpCapability Shader
        (2 << 16) | 17, 39, // OpCapability Int8
        (2 << 16) | 17, 11, // OpCapability Int64：没有 64 位的类型，也去掉
        (4 << 16) | 5, 20, 0x00727473, 0, // OpName %20 "str"
        (4 << 16) | 21, 1, 32, 0, // %1 = OpTypeInt 32
        (4 << 16) | 21, 2, 8, 0, // %2 = OpTypeInt 8
        (4 << 16) | 43, 1, 3, 2, // %3 = OpConstant %1 2
        (4 << 16) | 28, 4, 2, 3, // %4 = OpTypeArray %2 %3
        (4 << 16) | 32, 5, 7, 4, // %5 = OpTypePointer Function %4
        (4 << 16) | 43, 2, 6, 97, // %6 = OpConstant %2 97
        (5 << 16) | 44, 4, 7, 6, 6, // %7 = OpConstantComposite %4 %6 %6
        (4 << 16) | 32, 8, 7, 1, // %8 = OpTypePointer Function %1
        (2 << 16) | 19, 9, // %9 = OpTypeVoid
        (3 << 16) | 33, 10, 9, // %10 = OpTypeFunction %9
        (5 << 16) | op_function, 9, 11, 0, 10,
        (2 << 16) | 248, 12, // OpLabel
        (5 << 16) | op_variable, 5, 20, 7, 7, // %20：没人碰
        (4 << 16) | op_variable, 8, 21, 7, // %21：下面存了一次
        (3 << 16) | 62, 21, 3, // OpStore %21 %3
        (1 << 16) | 253, // OpReturn
        (1 << 16) | op_function_end,
    };
    var bytes: [words.len * 4]u8 = undefined;
    for x, i in words, [0..) { mem.write(u32, bytes[4 * i ..].ptr, x, .little); }
    const out = drop_unused(a, &bytes);
    defer mem.free(a, out);
    // 去掉的：两条能力、名字、%2、%4、%5、%6、%7、%20
    try #expect(out.len == bytes.len - (2 + 2 + 4 + 4 + 4 + 4 + 4 + 5 + 5) * 4);
    var seen8 = false;
    var kept = false;
    var at: usize = 5;
    while (at < out.len / 4) {
        const head = mem.read(u32, out[4 * at ..].ptr, .little);
        const second = mem.read(u32, out[4 * at + 4 ..].ptr, .little);
        if (head & 0xFFFF == 17 and second == 39) seen8 = true;
        if (head & 0xFFFF == 43 and mem.read(u32, out[4 * at + 8 ..].ptr, .little) == 3) kept = true; // %3 还被 OpStore 用着
        at += (head >> 16) as usize;
    }
    try #expect(!seen8 and kept);
    // 没什么可删的原样
    const same = drop_unused(a, out);
    defer mem.free(a, same);
    try #expect(same == out);
}

// 手拼的小模块：一条取成员的指令，两个下标都是 64 位的常量（一个值是 1，模块里有 32 位的 1；一个是 5，没有）
test "SPIR-V：取成员的 64 位常量下标换成 32 位的，换下来的 64 位常量、类型和 Int64 的能力一起去掉" {
    const a = testing.allocator();
    const words = [_]u32{
        magic, 0x00010600, 0, 30, 0,
        (2 << 16) | 17, 1, // OpCapability Shader
        (2 << 16) | 17, 11, // OpCapability Int64
        (4 << 16) | 21, 1, 32, 0, // %1 = OpTypeInt 32 0
        (4 << 16) | 21, 2, 64, 0, // %2 = OpTypeInt 64 0
        (4 << 16) | 43, 1, 3, 1, // %3 = OpConstant %1 1
        (5 << 16) | 43, 2, 4, 1, 0, // %4 = OpConstant %2 1
        (5 << 16) | 43, 2, 5, 5, 0, // %5 = OpConstant %2 5
        (2 << 16) | 19, 9, // %9 = OpTypeVoid
        (3 << 16) | 33, 10, 9, // %10 = OpTypeFunction %9
        (5 << 16) | op_function, 9, 11, 0, 10,
        (2 << 16) | 248, 12, // OpLabel
        (6 << 16) | 66, 20, 21, 22, 4, 5, // %21 = OpInBoundsAccessChain %20 %22 %4 %5
        (1 << 16) | 253, // OpReturn
        (1 << 16) | op_function_end,
    };
    var bytes: [words.len * 4]u8 = undefined;
    for x, i in words, [0..) { mem.write(u32, bytes[4 * i ..].ptr, x, .little); }
    const out = tidy(a, &bytes);
    defer mem.free(a, out);
    // 多了一个 32 位的 5（4 个字），少了 Int64 的能力（2）、64 位的类型（4）和两个常量（各 5）
    try #expect(out.len + (2 + 4 + 5 + 5 - 4) * 4 == bytes.len);
    try #expect(mem.read(u32, out[12..].ptr, .little) == 31); // 用过的 id 多了一个
    var at: usize = 5;
    var ok = false;
    while (at < out.len / 4) {
        const head = mem.read(u32, out[4 * at ..].ptr, .little);
        if (head & 0xFFFF == 66) // 下标成了 %3（现成的 1）和 %30（补的 5）
            ok = mem.read(u32, out[4 * at + 16 ..].ptr, .little) == 3
                and mem.read(u32, out[4 * at + 20 ..].ptr, .little) == 30;
        try #expect(!(head & 0xFFFF == 17 and mem.read(u32, out[4 * at + 4 ..].ptr, .little) == 11));
        at += (head >> 16) as usize;
    }
    try #expect(ok);
}

test "SPIR-V：后端补的辅助函数的 Export 修饰和 Linkage 的能力去掉；有 Import 的时候能力留着" {
    const a = testing.allocator();
    const name = [_]u32{ 0x6c6c6966, 0x00000000 }; // "fill"
    const head = [_]u32{
        magic, 0x00010600, 0, 30, 0,
        (2 << 16) | 17, 1, // OpCapability Shader
        (2 << 16) | 17, 5, // OpCapability Linkage
        (6 << 16) | 71, 11, 41, name[0], name[1], 0, // OpDecorate %11 LinkageAttributes "fill" Export
    };
    const tail = [_]u32{
        (2 << 16) | 19, 9, // %9 = OpTypeVoid
        (3 << 16) | 33, 10, 9, // %10 = OpTypeFunction %9
        (5 << 16) | op_function, 9, 11, 0, 10,
        (2 << 16) | 248, 12, // OpLabel
        (1 << 16) | 253, // OpReturn
        (1 << 16) | op_function_end,
    };
    const more = [_]u32{ (6 << 16) | 71, 13, 41, name[0], name[1], 1 }; // OpDecorate %13 LinkageAttributes "fill" Import
    var bytes: [(head.len + more.len + tail.len) * 4]u8 = undefined;
    // 只有 Export：修饰（6 个字）和能力（2 个字）都没了
    for x, i in head, [0..) { mem.write(u32, bytes[4 * i ..].ptr, x, .little); }
    for x, i in tail, [0..) { mem.write(u32, bytes[4 * (head.len + i) ..].ptr, x, .little); }
    const plain = bytes[0 .. (head.len + tail.len) * 4];
    const out = tidy(a, plain);
    defer mem.free(a, out);
    try #expect(out.len + (6 + 2) * 4 == plain.len);
    // 另有一个 Import：只删 Export 的那条
    for x, i in more, [0..) { mem.write(u32, bytes[4 * (head.len + i) ..].ptr, x, .little); }
    for x, i in tail, [0..) { mem.write(u32, bytes[4 * (head.len + more.len + i) ..].ptr, x, .little); }
    const kept = tidy(a, &bytes);
    defer mem.free(a, kept);
    try #expect(kept.len + 6 * 4 == bytes.len);
}

test "SPIR-V：取成员的下标是从 32 位扩成 64 位的：直接用扩之前的值，扩的那条、64 位的类型和 Int64 的能力一起去掉" {
    const a = testing.allocator();
    const words = [_]u32{
        magic, 0x00010600, 0, 30, 0,
        (2 << 16) | 17, 1, // OpCapability Shader
        (2 << 16) | 17, 11, // OpCapability Int64
        (4 << 16) | 21, 1, 32, 0, // %1 = OpTypeInt 32 0
        (4 << 16) | 21, 2, 64, 0, // %2 = OpTypeInt 64 0
        (2 << 16) | 19, 9, // %9 = OpTypeVoid
        (3 << 16) | 33, 10, 9, // %10 = OpTypeFunction %9
        (5 << 16) | op_function, 9, 11, 0, 10,
        (2 << 16) | 248, 12, // OpLabel
        (4 << 16) | 113, 2, 14, 13, // %14 = OpUConvert %2 %13
        (5 << 16) | 66, 20, 21, 22, 14, // %21 = OpInBoundsAccessChain %20 %22 %14
        (1 << 16) | 253, // OpReturn
        (1 << 16) | op_function_end,
    };
    var bytes: [words.len * 4]u8 = undefined;
    for x, i in words, [0..) { mem.write(u32, bytes[4 * i ..].ptr, x, .little); }
    const out = tidy(a, &bytes);
    defer mem.free(a, out);
    // 少了 Int64 的能力（2）、64 位的类型（4）、扩的那条（4）；32 位的类型在这个小模块里没人引用（%13 没写定义），也删了（4）
    try #expect(out.len + (2 + 4 + 4 + 4) * 4 == bytes.len);
    var at: usize = 5;
    var ok = false;
    while (at < out.len / 4) {
        const head = mem.read(u32, out[4 * at ..].ptr, .little);
        if (head & 0xFFFF == 66) ok = mem.read(u32, out[4 * at + 16 ..].ptr, .little) == 13;
        at += (head >> 16) as usize;
    }
    try #expect(ok);
}
