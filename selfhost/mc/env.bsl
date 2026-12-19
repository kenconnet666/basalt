// 各架构的后端共用的外部环境（选指令、写常量数据时用）：目标文件、符号名、源码位置、错误编号、类型的布局、C 的调用约定的分类
import basalt.bir.ir;
import basalt.front.hir;
import basalt.front.types.{Type};
import basalt.front.checker.{Span};
import basalt.platform.target as platform;
import basalt.abi.cconv;
import .object.{Module};
import .backend.{Backend};

// 外面给的：目标文件、符号名、源码位置（panic 的消息带文件和行）、错误编号、类型的布局
pub const Env = struct {
    module: *Module,
    backend: Backend, // 选指令、汇编、转接函数这些（各架构的后端实现）
    windows: bool,
    checks: bool,
    debug: bool, // 出变量的调试信息
    layout: *const platform.Layout,
    ctx: *anyopaque,
    callee_name: *fn (*anyopaque, *hir.Function) []const u8, // 调这个函数用的符号名（export 的体是 名字.impl）
    global_name: *fn (*anyopaque, *hir.Global) []const u8, // 全局变量的符号名（LLVM 那边按它定义）
    error_code: *fn (*anyopaque, []const u8) u16,
    const_array: *fn (*anyopaque, *hir.Expr) []const u8, // data.const_array 收不了的常量数组（BIR 的 static_slice）：混用时 LLVM 那边建好，给它的符号名
    fn_pointer: *fn (*anyopaque, *hir.Function, *Type) []const u8, // 函数当 *fn 的值：按 C 的约定的入口（两边传法不一样时是转接函数 名字.cfn）
    where: *fn (*anyopaque, Span) Where,
    error_names: *fn (*anyopaque) []const []const u8, // 按编号的错误名（调试信息里错误集的枚举）
    cconv: cconv.Cx, // C 的调用约定的分类（abi/cconv.bsl，不碰 LLVM）：照它放寄存器、栈
    cpu_features: []const []const u8 = &.{}, // 目标 CPU 档一定有的特性（platform.Cpu：fma 这些能直接用指令）
    inline_body: ?*fn (*anyopaque, *hir.Function) ?*const ir.Function = null, // release 档：被调的能抄进来时给它的 BIR（unit.bsl），null 是不内联
};

pub const Where = struct { file: []const u8, line: u32 };
