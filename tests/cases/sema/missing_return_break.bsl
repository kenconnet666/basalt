// 循环从表达式里跳得出来：后面漏写 return 要报（以前当成走不到末尾、放过去了）
fn next(n: *i32) ?i32 {
    if (n.* == 0) return null;
    n.* -= 1;
    return n.*;
}

pub fn f(n: *i32) i32 {
    var s: i32 = 0;
    while (true) { s += (next(n) ?? break); }
} // #error(S014): reaches the end without 'return'
