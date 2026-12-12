//*
HIR → LLVM IR（自举 ④，照 C++ 的 compiler/codegen/emit_ir.cpp 改写）。LLVM 经它的 C 接口：llvm.bsl 是 tools/gen_llvm_c.py
照 SDK 的头文件生成的绑定，运行时从库里按名字取函数（同 selfhost/capi.bsl 载 basalt.dll）。
现在有：找库、载库（Llvm.open）。生成是接下来的几步（docs/plan.md 的自举一行）。
*//

import builtin;
import std.core.c;
import std.core.mem;
import std.core.fmt;
import std.core.io.process;
import .llvm;

pub const Error = error{ not_found, missing_symbol, out_of_memory };

// LLVM 的 C 接口所在的库：Windows 是 libLLVM-<版本>.dll（和 basalt.dll 放在一起）；
// Linux 的工具链里 LLVM 静态链在 libbasalt.so 里，从它取（要它露出 LLVM* 的符号：Linux 那一步）
pub const Llvm = struct {
    lib: c.Library,
    api: llvm.Api,

    // 找库载进来：先 BASALT_LIB 指的库旁边的，再这个程序旁边的，最后按名字找（同 capi.bsl 找 basalt.dll）；缺函数是 missing_symbol
    pub fn open(a: mem.Allocator) Error!Llvm {
        const name = lib_name(a) catch return error.out_of_memory;
        defer mem.free(a, name);
        const near = process.env_var(a, "BASALT_LIB") catch return error.out_of_memory;
        defer if (near) |p| mem.free(a, p);
        const self = process.exe_path(a) catch return error.out_of_memory;
        defer if (self) |p| mem.free(a, p);
        var lib: ?c.Library = null;
        const bases = [_]?[]u8{ near, self };
        for (bases) |base| {
            const bp = base orelse continue;
            if (lib != null) break;
            const path = sibling(a, bp, name) catch return error.out_of_memory;
            defer mem.free(a, path);
            lib = c.Library.open(path) catch null;
        }
        if (lib == null) lib = c.Library.open(name) catch return error.not_found;
        var l = lib.?;
        const api = llvm.Api.load(&l) orelse {
            l.deinit();
            return error.missing_symbol;
        };
        return .{ .lib = l, .api };
    }

    pub fn deinit(self: *Llvm) void {
        self.lib.deinit();
    }
};

fn lib_name(a: mem.Allocator) mem.Error![]u8 {
    if (builtin.os == .windows) return fmt.alloc_print(a, $"libLLVM-{llvm.version_major}.dll");
    return mem.dupe(a, u8, "libbasalt.so");
}

// path 所在的目录里的 name
fn sibling(a: mem.Allocator, path: []const u8, name: []const u8) mem.Error![]u8 {
    var cut: usize = 0;
    for (path, 0..) |ch, i| {
        if (ch == '/' or ch == '\\') cut = i + 1;
    }
    return fmt.alloc_print(a, $"{path[0..cut]}{name}");
}

import std.core.testing;

// 测试用：在 ctx 里建一个模块，里面是 fn answer() i32 { return 42; }
fn answer_module(api: *const llvm.Api, ctx: *llvm.Context) *llvm.Module {
    const m = api.module_create_with_name_in_context("smoke", ctx);
    const i32_t = api.int32_type_in_context(ctx);
    const f = api.add_function(m, "answer", api.function_type(i32_t, null, 0, 0));
    const b = api.create_builder_in_context(ctx);
    defer api.dispose_builder(b);
    api.position_builder_at_end(b, api.append_basic_block_in_context(ctx, f, "entry"));
    _ = api.build_ret(b, api.const_int(i32_t, 42, 0));
    return m;
}

test "llvm-c：载入 libLLVM，建一个返回 42 的函数，校验过，打出的 IR 里有它" {
    if (builtin.os != .windows) return; // Linux 的 libbasalt.so 还没露出 LLVM* 的符号
    const a = testing.allocator();
    var l = try Llvm.open(a);
    defer l.deinit();
    const api = &l.api;
    const ctx = api.context_create();
    defer api.context_dispose(ctx);
    const m = answer_module(api, ctx);
    defer api.dispose_module(m);
    var why: ?[*:0]u8 = null;
    try #expect(api.verify_module(m, .return_status_action, &why) == 0);
    if (why) |w| api.dispose_message(w);
    const ir = api.print_module_to_string(m).?;
    defer api.dispose_message(ir);
    const text = c.span(ir);
    try #expect(text.index_of("define i32 @answer()") != null);
    try #expect(text.index_of("ret i32 42") != null);
}

test "llvm-c：LLJIT 把生成的函数编成机器码、直接调（生成的测试以后这样跑）" {
    if (builtin.os != .windows) return;
    const a = testing.allocator();
    var l = try Llvm.open(a);
    defer l.deinit();
    const api = &l.api;
    api.initialize_x86_target_info();
    api.initialize_x86_target();
    api.initialize_x86_target_mc();
    api.initialize_x86_asm_printer();
    var jit: ?*llvm.OrcLljit = null;
    try #expect(api.orc_create_lljit(&jit, null) == null);
    defer _ = api.orc_dispose_lljit(jit);
    const ctx = api.context_create();
    const tsc = api.orc_create_new_thread_safe_context_from_llvm_context(ctx); // 上下文交给它管
    defer api.orc_dispose_thread_safe_context(tsc);
    const tsm = api.orc_create_new_thread_safe_module(answer_module(api, ctx), tsc);
    try #expect(api.orc_lljit_add_llvmir_module(jit, api.orc_lljit_get_main_jit_dylib(jit), tsm) == null);
    var addr: u64 = 0;
    try #expect(api.orc_lljit_lookup(jit, &addr, "answer") == null);
    const f = #ptr_from_int(*fn () i32, addr as usize);
    try #expect(f() == 42);
}
