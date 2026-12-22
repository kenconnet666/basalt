//*
带类型的模糊测试输入（docs/syntax.md 第 18 节）：`fuzz "…" |n: u16, p: Point, s: []const u8| { … }` 的参数由这里从字节切出来——
检查器在块的开头调 begin(data)，每个参数调 take(它的类型, 是不是最后一个)。切法（自己定的，思路同 Rust 的 arbitrary）：
定长的（整数、浮点、bool、枚举、数组、结构体）从前面按需要的字节取，取完了补 0；切片先取一个 u32 定长度（按剩下的字节收窄，
不会凭空要很多）；最后一个参数是切片时拿走剩下的全部；可选的、联合先取字节定是哪种。字节一样切出的值就一样（语料能复现）。
切片和指针从这个线程的一个 Arena 分配，下一轮 begin 时整个放掉（不算进测试分配器的泄漏）。
*//

import std.core.mem;
import std.core.c;
import ..runtime;
import ..runtime.test_alloc;
import ..runtime.streams;

extern fn bs_trace_reset() void;
extern fn abort() noreturn;
extern fn bs_rt_init(argc: i32, argv: ?[*][*:0]const u8) void;
extern fn bs_test_init() void;

// 生成的 LLVMFuzzerInitialize 转过来：初始化进程，panic 交给 libFuzzer；同测试一样固定哈希的种子
export fn bs_fuzz_init(argc: *i32, argv: *?[*][*:0]const u8) i32 {
    runtime.fuzz_abort = abort;
    bs_rt_init(argc.*, argv.*);
    bs_test_init();
    return 0;
}

// libFuzzer 每轮输入共用一个进程。清掉上一轮错误，检查全局测试分配器后再通知它保存输入。
export fn bs_fuzz_one(
    run: *fn ([*]const u8, usize) u16, data: [*]const u8, size: usize, names: ?[*]const [*:0]const u8
) i32 {
    bs_trace_reset();
    const err = run(data, size);
    const leaked = test_alloc.finish_input();
    if (err != 0) {
        if (names != null) {
            if (c.span(names[err]) != "expect_failed") _ = runtime.report_error(err, names);
        }
    }
    if (err != 0 or leaked) {
        streams.flush_stdout();
        streams.flush_stderr();
        abort();
    }
    return 0;
}

threadlocal var input: []const u8 = "";
threadlocal var arena: ?mem.Arena = null;

// 新的一轮：记下这次的字节，放掉上一轮分配的
pub fn begin(data: []const u8) void {
    input = data;
    if (arena) |*a| {
        a.reset();
    } else {
        arena = mem.Arena.init(mem.c_allocator());
    }
}

// 切出一个 T；rest：是最后一个参数（切片拿走剩下的全部）
pub fn take(T: type, comptime rest: bool) T {
    if (#type_kind(T) == .bool) {
        return (byte() & 1) != 0;
    } else if (#type_kind(T) == .int) {
        return int(T);
    } else if (#type_kind(T) == .float) {
        return #bit_cast(T, int(#Int(.unsigned, #bits(T))));
    } else if (#type_kind(T) == .enum_) {
        const k = (int(u32) as usize) % #fields(T).len;
        var i: usize = 0;
        for m in #fields(T) {
            if (i == k) return m.value as T;
            i += 1;
        }
        unreachable;
    } else if (#type_kind(T) == .optional) {
        if ((byte() & 1) == 0) return null;
        return take(#elem(T), rest);
    } else if (#type_kind(T) == .pointer) {
        const p = mem.create(alloc(), #elem(T)).!;
        p.* = take(#elem(T), rest);
        return p;
    } else if (#type_kind(T) == .array) {
        var out: T = undefined;
        for *x in &out { x.* = take(#elem(T), false); }
        return out;
    } else if (#type_kind(T) == .slice) {
        const E = #elem(T);
        const size = #max(#size_of(E), 1);
        const n = if (rest) input.len / size else (int(u32) as usize) % (input.len / size + 1);
        if (E == u8) { // 字节的直接指着输入（可写的拷一份）
            const s = input[0..n];
            input = input[n..];
            if (T == []const u8) return s;
            return mem.dupe(alloc(), u8, s);
        }
        const out = mem.alloc(alloc(), E, n);
        for *x in out { x.* = take(E, false); }
        return out;
    } else if (#type_kind(T) == .struct_) {
        var out: T = undefined;
        for f in #fields(T) { #field(out, f.name) = take(f.type, false); }
        return out;
    } else if (#type_kind(T) == .union_) {
        const k = (int(u32) as usize) % #fields(T).len;
        var i: usize = 0;
        for f in #fields(T) {
            if (i == k) {
                if (comptime f.type == void) return #union_init(T, f.name);
                return #union_init(T, f.name, take(f.type, false));
            }
            i += 1;
        }
        unreachable;
    } else {
        #compile_error($"a fuzz block can't take {#type_name(T)} (bool, numbers, enums, optionals, pointers, arrays, slices, structs and unions work)");
    }
}

fn byte() u8 {
    if (input.len == 0) return 0;
    const b = input[0];
    input = input[1..];
    return b;
}

// 一个整数：需要的字节从前面取（小端），不够补 0
fn int(T: type) T {
    const n = (#bits(T) + 7) / 8;
    var bytes: [n]u8 = undefined;
    for *b in &bytes { b.* = byte(); }
    const all = mem.le(#bit_cast(#Int(.unsigned, n * 8), bytes));
    return #bit_cast(T, #trunc(#Int(.unsigned, #bits(T)), all));
}

fn alloc() mem.Allocator {
    if (arena) |*a| return a.allocator();
    unreachable; // begin 先调过
}
