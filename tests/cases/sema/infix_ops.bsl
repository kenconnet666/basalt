// 符号运算符和 |>、** 的编译期检查（syntax.md 第 6.4 节）：没写的、没 import 的、模块里只能写符号运算符、|> 不能定义、
// 参数个数、import 不存在的；|> 右边要是调用；整数的 ** 的指数
import ._modules.infix.{operator⊕};
import ._modules.infix.{operator∩}; // #error(S012): has no pub 'operator∩'

const Box = struct {
    v: i32,

    pub fn operator|>(a: Box, b: Box) Box { // #error(S005): '|>' is built in
        return a;
    }
};

pub fn operator+(a: Box, _b: Box) Box { // #error(S005): goes inside a struct, union or enum
    return a;
}

pub fn operator×(a: Box, _b: Box, _c: Box) Box { // #error(S010): takes 2 parameters
    return a;
}

fn f(x: i32) i32 {
    return x;
}

pub fn main() void {
    const a = Box{ .v = 1 };
    _ = a ⊗ a; // #error(S012): no 'operator⊗' takes
    const u: u32 = 1;
    _ = u ∪ u; // #error(S012): import a module's
    _ = u ⊕ u;
    _ = 1 |> 5; // #error(S002): puts the left side in as the first argument
    const s: i32 = 2;
    const n: i32 = 3;
    _ = s ** n; // #error(S002): unsigned integer, found i32
    _ = s ** -1; // #error(S007): negative power of an integer
    _ = s ** 0.5; // #error(S002): an integer to a float power
    const m: u32 = 2;
    _ = 2 ** m; // #error(S006): the base needs a type
    const big: u8 = 16;
    _ = big ** (2 as u32);
    _ = f(1);
}
