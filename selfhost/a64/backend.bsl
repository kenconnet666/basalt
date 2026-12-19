// AArch64 的后端接进 basalt.mc 的口（mc/backend.bsl 的 Backend）。现在只有选指令（select.bsl 的第一版）；
// @naked 的汇编、给 C 调的转接函数、C 的 main、测试的 main 还没做，给 error.unsupported（调用的地方照旧走 LLVM）
import std.core.mem;
import basalt.bir.ir;
import basalt.front.hir;
import basalt.front.types.{Type};
import basalt.mc.backend.{Backend};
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

    pub fn c_thunk(self: *A64, arena: *mem.Arena, env: Env, f: *hir.Function, name: []const u8, global: bool, why: *[]const u8) !void {
        _ = .{ self, arena, env, f, name, global };
        why.* = "a64: C thunk";
        return error.unsupported;
    }

    // 还不会写转接函数：都说要（*fn 的值照旧由 LLVM 那边给）
    pub fn needs_thunk(self: *A64, arena: *mem.Arena, env: Env, f: *hir.Function, sig: *Type) bool {
        _ = .{ self, arena, env, f, sig };
        return true;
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
