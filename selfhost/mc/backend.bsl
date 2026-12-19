// 各架构的后端接进来的几个口（mc/unit.bsl 按模块出目标文件、llvm/emit.bsl 按函数和 LLVM 混用时调）：
// 一个函数的 BIR 选指令编码、@naked 的汇编、给 C 调的转接函数、C 的 main、测试构建的 main。都编进 env.module；
// 收不了的给 error.unsupported、原因写进 why（调用的地方照旧走 LLVM）
import std.core.mem;
import basalt.bir.ir;
import basalt.front.hir;
import basalt.front.types.{Type};
import basalt.front.checker.{Span};
import .env.{Env, Where};
import .data.{Cx, TestRow};

pub const Backend = interface {
    // 一个函数：BIR（order 是块的生成顺序）→ 机器码，符号名 name
    fn function(self: *Self, arena: *mem.Arena, env: Env, f: *const ir.Function, src: *hir.Function, order: []const ir.Id, name: []const u8, global: bool, why: *[]const u8) !void;

    // @naked 的函数：体是几段汇编（#asm 的模板已经换好操作数），没有序言尾声
    fn naked(self: *Self, arena: *mem.Arena, env: Env, f: *hir.Function, texts: []const []const u8, why: *[]const u8) !void;

    // 给 C 调的转接函数（export 的名字、*fn 的入口）：按 C 的约定收参数，调 basalt 的函数
    fn c_thunk(self: *Self, arena: *mem.Arena, env: Env, f: *hir.Function, name: []const u8, global: bool, why: *[]const u8) !void;

    // 函数当 *fn 的值（按 C 的约定调）时要不要转接函数：两边传法不一样才要
    fn needs_thunk(self: *Self, arena: *mem.Arena, env: Env, f: *hir.Function, sig: *Type) bool;

    // C 的 main：存参数、调 main、按它的返回值退出
    fn c_main(self: *Self, cx: Cx, main: *hir.Function) !void;

    // 测试构建的 C main：测试表、跑测试的运行器
    fn c_test_main(self: *Self, cx: Cx, rows: []const TestRow, bench: bool, where: Where) !void;
};

// 给 C 调的转接函数的 BIR（各架构的 c_thunk 共用）：参数照原样交给 f（basalt 之间的约定；f 是 export 的，调的是 名字.impl），返回它的结果
pub fn thunk_body(a: mem.Allocator, f: *hir.Function) ir.Function {
    const ft = f.ty.!.data.function;
    var g = ir.Function{ .a, .name = f.symbol, .args = ft.params, .ret = ft.ret };
    const bb = g.block();
    const span = Span{};
    const args = mem.alloc(a, ir.Id, ft.params.len);
    for p, i in ft.params, [0..) { args[i] = g.put(bb, p, span, .param); }
    const call = g.put(bb, ft.ret, span, .{ .call = .{ .target = .{ .direct = f }, .sig = f.ty.!, .args } });
    const end: ir.Term = if (ft.ret.data == .noreturn) .unreachable_ else if (ft.ret.data == .void_) .ret_void else .{ .ret = call };
    g.finish(bb, span, end);
    return g;
}
