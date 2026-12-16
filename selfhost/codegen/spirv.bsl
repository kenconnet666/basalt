//*
SPIR-V 产物的修整（GPU 的模块出完 .spv 以后，driver/build.bsl 的 gpu_link 调）。

LLVM 23 的 SPIR-V 后端把模块里所有的全局变量列进每个入口的接口（SPIRVAsmPrinter::outputEntryPoints），Vulkan 却要求一个入口
至多用一个 push constant 的块（VUID-StandaloneSpirv-OpVariable-06673）：一个模块里几个计算核各有各的块时，每个入口都“有几个”。
这里照 spirv-opt 的 --remove-unused-interface-variables：每个入口的接口只留它的调用树里用到的全局变量（自己写的，没带 spirv-opt）。
按字解析（SPIR-V 规范第 2.3 节：5 个字的头，每条指令第一个字是“字数 << 16 | 操作码”）；认不得的形状原样返回。
*//

import std.core.mem;
import std.core.collections.{List, HashMap, Set};

const magic: u32 = 0x07230203;
const op_entry_point: u32 = 15;
const op_function: u32 = 54;
const op_function_end: u32 = 56;
const op_function_call: u32 = 57;
const op_variable: u32 = 59;

// 修整过的字节（从 a 分配，调用的人放）；不像 SPIR-V 的原样拷一份
pub fn trim_interfaces(a: mem.Allocator, bytes: []const u8) mem.Error![]u8 {
    if (bytes.len < 20 or bytes.len % 4 != 0) return mem.dupe(a, u8, bytes);
    const n = bytes.len / 4;
    const words = mem.alloc(a, u32, n) catch |err| return err;
    for i in [0..n) { words[i] = mem.read(u32, bytes.ptr + 4 * i, .little); }
    if (words[0] != magic) { const exit_value: mem.Error![]u8 = mem.dupe(a, u8, bytes); mem.free(a, words); return exit_value; };

    var arena = mem.Arena.init(a);
    const al = arena.allocator();
    // 第一遍：模块级的变量、每个函数直接用到的变量和调到的函数
    var globals: Set(u32) = .{};
    var uses: HashMap(u32, *Set(u32)) = .{}; // 函数 → 用到的变量（集合在区域里，跟着它放）
    var calls: HashMap(u32, *Set(u32)) = .{}; // 函数 → 调到的函数
    var func: ?u32 = null;
    var at: usize = 5;
    while (at < n) {
        const count = (words[at] >> 16) as usize;
        const op = words[at] & 0xFFFF;
        if (count == 0 or at + count > n) { const exit_value: mem.Error![]u8 = mem.dupe(a, u8, bytes); calls.deinit(al); uses.deinit(al); globals.deinit(al); arena.deinit(); mem.free(a, words); return exit_value; };
        const w = words[at .. at + count];
        if (op == op_function and count >= 3) {
            func = w[2];
            uses.put(al, w[2], new_set(al) catch |err| { calls.deinit(al); uses.deinit(al); globals.deinit(al); arena.deinit(); mem.free(a, words); return err; }) catch |err| { calls.deinit(al); uses.deinit(al); globals.deinit(al); arena.deinit(); mem.free(a, words); return err; };
            calls.put(al, w[2], new_set(al) catch |err| { calls.deinit(al); uses.deinit(al); globals.deinit(al); arena.deinit(); mem.free(a, words); return err; }) catch |err| { calls.deinit(al); uses.deinit(al); globals.deinit(al); arena.deinit(); mem.free(a, words); return err; };
        } else if (op == op_function_end) {
            func = null;
        } else if (func) |f| {
            if (op == op_function_call and count >= 4) _ = calls.get(f).?.put(al, w[3]) catch |err| { calls.deinit(al); uses.deinit(al); globals.deinit(al); arena.deinit(); mem.free(a, words); return err; };
            for id in ids(op, w) {
                if (globals.contains(id)) _ = uses.get(f).?.put(al, id) catch |err| { calls.deinit(al); uses.deinit(al); globals.deinit(al); arena.deinit(); mem.free(a, words); return err; };
            }
        } else if (op == op_variable and count >= 4) {
            _ = globals.put(al, w[2]) catch |err| { calls.deinit(al); uses.deinit(al); globals.deinit(al); arena.deinit(); mem.free(a, words); return err; };
        }
        at += count;
    }
    // 第二遍：改写入口的接口，别的照拷
    var out: List(u32) = .{};
    const run_trim_interfaces: Fn() mem.Error![]u8 = || => {
        out.append_slice(a, words[0..5]) catch |err| return err;
        at = 5;
        while (at < n) {
            const count = (words[at] >> 16) as usize;
            const w = words[at .. at + count];
            if (words[at] & 0xFFFF != op_entry_point or count < 4) {
                out.append_slice(a, w) catch |err| return err;
                at += count;
                continue;
            }
            // OpEntryPoint 执行模型 入口 名字（以 0 结尾、补到整字）接口……
            var name_end: usize = 3;
            while (name_end < count and (w[name_end] >> 24) != 0) name_end += 1;
            name_end += 1; // 带 0 的那个字
            if (name_end > count) {
                out.append_slice(a, w) catch |err| return err;
                at += count;
                continue;
            }
            var reach = reachable_uses(al, w[2], &uses, &calls) catch |err| return err;
            const start = out.items.len;
            out.append_slice(a, w[0..name_end]) catch |err| { reach.deinit(al); return err; };
            for id in w[name_end..] {
                if (!globals.contains(id) or reach.contains(id)) (out.push(a, id) catch |err| { reach.deinit(al); return err; });
            }
            const len = out.items.len - start;
            out.items[start] = ((len as u32) << 16) | op_entry_point;
            at += count;
            reach.deinit(al);
        }
        const result = mem.alloc(a, u8, out.items.len * 4) catch |err| return err;
        for x, i in out.items, [0..) { mem.write(u32, result.ptr + 4 * i, x, .little); }
        return result;
    };
    const outcome = run_trim_interfaces();
    out.deinit(a);
    calls.deinit(al);
    uses.deinit(al);
    globals.deinit(al);
    arena.deinit();
    mem.free(a, words);
    return outcome;
}

fn new_set(al: mem.Allocator) mem.Error!*Set(u32) {
    const s = mem.create(al, Set(u32)) catch |err| return err;
    s.* = .{};
    return s;
}

// 入口的调用树里用到的变量
fn reachable_uses(al: mem.Allocator, entry: u32, uses: *HashMap(u32, *Set(u32)), calls: *HashMap(u32, *Set(u32))) mem.Error!Set(u32) {
    var out: Set(u32) = .{};
    var seen: Set(u32) = .{};
    var todo: List(u32) = .{};
    todo.push(al, entry) catch |err| { todo.deinit(al); seen.deinit(al); return err; };
    while (todo.pop()) |f| {
        if (seen.put(al, f) catch |err| { todo.deinit(al); seen.deinit(al); return err; }) continue;
        if (uses.get(f)) |u| {
            var it = u.iter();
            while (it.next()) |id| _ = out.put(al, id) catch |err| { todo.deinit(al); seen.deinit(al); return err; };
        }
        if (calls.get(f)) |cs| {
            var it = cs.iter();
            while (it.next()) |g| (todo.push(al, g) catch |err| { todo.deinit(al); seen.deinit(al); return err; });
        }
    }
    const outcome: mem.Error!Set(u32) = out;
    todo.deinit(al);
    seen.deinit(al);
    return outcome;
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
    const out = trim_interfaces(a, &bytes) catch |err| return err;
    var got: [words.len]u32 = undefined;
    for i in [0 .. out.len / 4) { got[i] = mem.read(u32, out[4 * i ..].ptr, .little); }
    // 入口 1：%10（经函数 3；它读的 %12 本来就没列，不加）；入口 2：%11（Aligned 10 不算）
    #expect(got[5] == ((5 << 16) | op_entry_point) and got[9] == 10) catch |err| { mem.free(a, out); return err; };
    #expect(got[10] == ((5 << 16) | op_entry_point) and got[14] == 11) catch |err| { mem.free(a, out); return err; };
    #expect(out.len == bytes.len - 3 * 4) catch |err| { mem.free(a, out); return err; };
    // 不是 SPIR-V 的原样
    const junk = trim_interfaces(a, "not spir-v at all") catch |err| { mem.free(a, out); return err; };
    #expect(junk == "not spir-v at all") catch |err| { mem.free(a, junk); mem.free(a, out); return err; };
    mem.free(a, junk);
    mem.free(a, out);
}
