//*
HIR（第十三批“自举”的 ③）：检查的产物。现在只有解析声明用到的部分——函数和全局变量的声明、编译期的值、泛型实例的绑定；
表达式和语句是下一步（plan.md 的“自举”一行）。和 C++ 版（compiler/sema/hir.h）不同的、自己定的：编译期的值是一个标签联合
（`Value`），不借表达式节点；泛型实例的绑定、接口默认实现的 Self 直接放在函数上，不另开旁表。
*//

import std.core.collections.{HashMap};
import ..syntax.ast;

// 编译期的值：泛型的实参、数组的长度、类型的别名……整数按 128 位存（标签、长度、实参都够），ty 是它落到的类型（没落地的是 untyped_int）
pub const Value = union(enum) {
    int: Int,
    bool_: bool,
    str: []const u8,
    ty: *Type,
};

pub const Int = struct {
    v: i128,
    ty: *Type,
};

// 泛型实例的绑定：参数名 → 实参（类型参数是 .ty）
pub const Env = HashMap([]const u8, Value);

pub const Function = struct {
    decl: *ast.FnDecl,
    owner: ?*Type = null, // 方法：所属的类型
    display: []const u8, // 报错里的名字：Vec2.len
    symbol: []const u8, // 符号名：geo.Vec2.len（extern / export 的是写的名字）
    unit: u32, // 在哪个模块的检查器里查
    ty: ?*Type = null, // 签名（function）；泛型类型实例的方法用到时才定
    env: ?*Env = null, // 泛型类型实例的方法：实例的绑定
    self_t: ?*Type = null, // 接口默认实现的实例：Self 是具体的类型
    is_extern: bool = false,
    is_export: bool = false,
    variadic: bool = false,
    sig_pending: bool = false, // 泛型类型实例的方法：签名还没定（method_of 时定）
    comptime_only: bool = false, // 收插值字符串、每次贴时定的尾随块：只能贴进调用处，自己不生成
    inline_always: bool = false,
};

pub const Global = struct {
    name: []const u8,
    symbol: []const u8,
    span: ast.Span,
    unit: u32,
    ty: ?*Type = null, // 只解析声明时没写类型的是 null
    is_mut: bool = false,
    is_threadlocal: bool = false,
    is_extern: bool = false,
};
