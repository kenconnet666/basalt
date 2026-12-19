// AArch64 的后端接进 basalt.mc 的口（mc/backend.bsl 的 Backend）：选指令（select.bsl 的第一版）；给 C 调的转接函数只收
// 两边传法一样的签名（select.plain_c）、要挪参数的按 AAPCS64 换（select.c_entry、cabi.bsl）。@naked 的汇编、C 的 main、测试的 main 还没做，给 error.unsupported（调用的地方照旧走 LLVM）
import std.core.mem;
import basalt.bir.ir;
import basalt.front.hir;
import basalt.front.types.{Type};
import basalt.mc.backend.{Backend, thunk_body};
import basalt.mc.env.{Env, Where};
import basalt.mc.data.{Cx, TestRow};
import .select;

pub const A64 = struct {
    pub fn function(self: *A64, arena: *mem.Arena, env: Env, f: *const ir.Function, src: *hir.Function, order: []const ir.Id, name: []const u8, global: bool, why: *[]const u8) !void {
        _ = self;
        try select.function(arena, env, f, src, order, name, global, why);
    }

    pub fn naked(self: *A64, arena: *mem.Arena, env: Env, f: *hir.Function, texts: []const []const u8, why: *[]const u8) !void {
        _ = .{ self, arena, env, f, texts };
        why.* = "a64: naked function";
        return error.unsupported;
    }

    // 两边传法一样的签名：入口就是一个普通的函数“收参数、调 名字.impl、返回”（参数不用挪），照常选指令；
    // 留着自己的帧（调用栈里看得到导出的入口，debug 和 release 一样深）。要挪参数的（聚合拆进寄存器的……）由 select.c_entry 按 cabi 的位置换
    pub fn c_thunk(self: *A64, arena: *mem.Arena, env: Env, f: *hir.Function, name: []const u8, global: bool, why: *[]const u8) !void {
        _ = self;
        if (!select.plain_c(arena, env, f.ty.!)) return select.c_entry(arena, env, f, name, global, why); // 要挪参数的
        var e = env;
        e.debug = false; // 转接函数没有自己的变量
        var g = thunk_body(arena.allocator(), f);
        const order = [_]ir.Id{0};
        try select.function(arena, e, &g, f, &order, name, global, why);
        if (global) env.module.pin_last(); // export 的名字：不管 roots 怎么定都是全局的
    }

    // *fn 的值：两边传法一样的直接给函数本身（C 的函数、裸函数本来就是）
    pub fn needs_thunk(self: *A64, arena: *mem.Arena, env: Env, f: *hir.Function, sig: *Type) bool {
        _ = self;
        if (f.is_extern or f.naked) return false;
        return !select.plain_c(arena, env, sig);
    }

    pub fn c_main(self: *A64, cx: Cx, main: *hir.Function) !void {
        _ = .{ self, cx, main };
        return error.unsupported;
    }

    pub fn c_test_main(self: *A64, cx: Cx, rows: []const TestRow, bench: bool, where: Where) !void {
        _ = .{ self, cx, rows, bench, where };
        return error.unsupported;
    }
};

var instance = A64{};

pub fn backend() Backend {
    return &instance as Backend;
}
