// 编译期求值（syntax.md 第 16 节）：检查时直接解释查好的 HIR（和生成 IR 用的是同一份）。
#pragma once

#include "sema/hir.h"
#include "syntax/source.h"

#include <functional>

namespace bs {

// 求值时要检查器帮忙的
struct ComptimeHooks {
    // 调到的函数还没查函数体的先查；返回有没有体（extern 的、查出错的没有）
    std::function<bool(hir::Function *)> ensure_body;
    // 外层函数里初值是常量的 const 局部变量（编译期也能读）：给它的初值，不是的给空
    std::function<hir::Expr *(const hir::Local *)> const_local;
};

// 算 e 的值（它要的前置语句已经在 e 里：StmtExpr）。成功给常量的 HIR（IntConst、StructInit、StrConst……），
// 失败报 S028（报在 at，note 指出在哪、经过哪些调用）返回空；quiet 时不报
hir::Expr *comptime_eval(hir::Program &P, TypeTable &T, Diags &D, const ComptimeHooks &hooks, hir::Expr *e, Span at, bool quiet = false);

} // namespace bs
