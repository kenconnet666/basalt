// 函数、分支和循环有自己的语句体。独立的花括号和带值跳转不再是表达式。
fn removed(n: u32) void {
    { use(n); } // #error(P001): standalone blocks are not supported
    done: { break :done; } // #error(P001): labeled blocks are not supported
    const a = { return; }; // #error(P001): standalone blocks are not supported
    const b = finish: { break :finish n; }; // #error(P001): labeled blocks are not supported
    const c = comptime blk: { break :blk 2; }; // #error(P001): labeled blocks are not supported
    outer: while (n > 0) {
        break :outer 42; // #error(P001): 'break' cannot carry a value
    }
    while (n > 0) break 1; // #error(P001): 'break' cannot carry a value
    if (n == 0) { use(n); } else { use(1); }
    call(|| => { return; });
}
