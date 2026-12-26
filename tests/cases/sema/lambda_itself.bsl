// 没写类型的 lambda 自己调自己：说该写类型
pub fn main() void {
    const fact = |n: i32| => if (n < 2) 1 else n * fact(n - 1); // #error(S001): a lambda that calls itself needs its type written: 'const fact: Fn(…) … = |…| => …'
    _ = fact(3);
}
