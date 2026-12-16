// 与 selfhost/object/test.bsl 的双 ABI 指令样例对应。两个编译单元用不同的函数验证合并后的地址。
extern fn object_external(value: i32) i32;

export fn object_branch(x: i32) i32 {
    const next = x +% 3;
    if (next < 0) return next;
    return object_external(next);
}

export fn object_second(x: i32) i32 {
    const next = x +% 3;
    if (next < 0) return next;
    return object_external(next);
}
