// 宿主程序内部的宽整数辅助函数。复用 C ABI 转接层，Win64 的参数按地址传入，返回值走 XMM0。
// 只用 u64 除法和移位相减，不能在这里生成对这些入口自身的调用。
import .soft_int;

export fn __udivti3(n: u128, d: u128) u128 {
    return soft_int.udivmod(u128, n, d, null);
}

export fn __umodti3(n: u128, d: u128) u128 {
    var r: u128 = 0;
    _ = soft_int.udivmod(u128, n, d, &r);
    return r;
}

export fn __divti3(n: i128, d: i128) i128 {
    return soft_int.sdivmod(i128, n, d, null);
}

export fn __modti3(n: i128, d: i128) i128 {
    var r: i128 = 0;
    _ = soft_int.sdivmod(i128, n, d, &r);
    return r;
}
