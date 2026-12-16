// 文档注释的标签（syntax.md 第 1.2 节，S108）：@param 要是真有的参数、不重复；返回 void 的不写 @return；
// 写明了的错误集里才有的 @error；只有函数（和类型构造器）收 @param；拼错了的标签；写对的不报；
// 别的 @词开头的行是正文；块和 // 连着的是同一段

//*
矩形的面积。

宽乘高，不查溢出。
@param w - 宽度（像素）
@param h: 高度
@return 面积
@example
    const a = area(3, 4);
@see Size
*//
pub fn area(w: u32, h: u32) u32 {
    return w * h;
}

// @param width 没有这个参数 // #error(S108): there's no parameter 'width'
// @param w 宽
// @param w 又写了一遍 // #error(S108): documented twice
fn twice_documented(w: u32) u32 {
    return w;
}

// @return 什么都不返回 // #error(S108): returns nothing
fn nothing() void {}

const LoadError = error{ missing, corrupt };

//*
读一个文件。
@param path 路径
@error missing 文件不在
*//
// @error timeout 不在错误集里 // #error(S108): 'error.timeout' isn't in the function's error set
fn load(path: []const u8) LoadError!u32 {
    if (path.len == 0) return error.missing;
    return error.corrupt;
}

// 推断的错误集：不查名字
// @error anything 随便写
fn inferred(x: u32) anyerror!u32 {
    if (x == 0) return error.zero;
    return x;
}

// 尺寸
// @param w 结构体没有参数 // #error(S108): only functions and type constructors take '@param'
// @parm w 拼错了 // #error(S108): unknown doc tag '@parm': did you mean '@param'?
// @throws 别的语言的写法 // #error(S108): did you mean '@error'?
// @todo 以后再说，是正文
pub const Size = struct {
    // 宽
    // @return 字段不收 // #error(S108): only functions take '@return'
    w: u32,
    h: u32,
};

// 一列 T。
// @param T 元素的类型
pub const Pair(T: type) = struct {
    a: T,
    b: T,
};

// @deprecated 用 area // #error(S108): write the attribute '@deprecated
fn old_area(w: u32) u32 {
    return w;
}

pub fn main() void {
    _ = area(1, 2);
    _ = twice_documented(1);
    nothing();
    _ = load("x") catch 0;
    _ = inferred(1) catch 0;
    _ = old_area(1);
    const s = Size{ .w = 1, .h = 2 };
    const p = Pair(u32){ .a = s.w, .b = s.h };
    _ = p;
}
