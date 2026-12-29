// lambda 和函数类型的编译期检查（syntax.md 第 13 节）；#fn_box 的在 fn_box.bsl
fn apply(f: Fn(i32) i32, x: i32) i32 {
    return f(x);
}

fn apply_ptr(f: *fn (i32) i32, x: i32) i32 {
    return f(x);
}

fn twice(f: Fn(Fn(i32) i32) i32) i32 {
    return f(|v| => v);
}

fn bare(f: fn (i32) i32) void { // #error(S018): a function type is written '*fn (…) R'
    _ = f;
}

const global_f: Fn(i32) i32 = |x| => x; // 函数外面也能写：没有东西可抓，就是个普通的函数
const global_bad: Fn(i32) i32 = |x| => x + nowhere; // #error(S001): unknown name 'nowhere'
const global_loose = |x| => x; // #error(S006): a lambda needs to know its function type here

fn uses() void {
    const zero: Fn() i32 = |_| => 1; // #error(S010): this lambda takes 1 parameter, but here it must take 0
    _ = zero;
    _ = apply(|| => 1, 0); // #error(S010): this lambda takes 0 parameters, but here it must take 1
    const k: i32 = 2;
    const loose = |x| => x; // #error(S006): a lambda needs to know its function type here
    const half = |x: i32, y| => x; // #error(S006): or give every parameter one
    const typed = |x: i32, y: u8| => x + y as i32 + k; // 参数的类型都写了：结果的类型从体来
    const kept: Fn(i32, u8) i32 = typed;
    _ = kept(1, "a"); // #error(S002): expected u8
    _ = apply_ptr(|x| => x * k, 1); // #error(S002): it can't use 'k'
    _ = apply(|x, y| => x + y, 1); // #error(S010): this lambda takes 2 parameters, but here it must take 1
    _ = apply(|x: u8| => x, 1); // #error(S002): this parameter is i32 here, not u8
    const p: *fn (i32) i32 = undefined;
    _ = apply(p, 1); // 函数指针能当 Fn 用（run/fn_from_pointer）
    const q: *fn (u8) i32 = undefined;
    _ = apply(q, 1); // #error(S002): expected Fn(i32) i32, found *fn (u8) i32
    _ = twice(|g| => g(k)); // 抓外层的 k：行
    _ = twice(|g| => apply(|v| => v + k, g(1))); // lambda 里的 lambda 抓最外层的 k：行
    _ = loose;
    _ = half;
}

// 带捕获的 lambda 返回出去、存到这一帧外面（上下文在栈上）：要 #fn_box
const Button = struct { on_click: Fn(i32) i32 = undefined };

var saved: ?Fn(i32) i32 = null;

fn escapes(b: *Button, k: i32) Fn(i32) i32 {
    b.on_click = |x| => x * k; // 后面又给 b.on_click 赋了不捕获的：出口时不悬空，不报
    saved = |x| => x - k; // #error(S031): so it can't be stored outside this function's frame
    var local = Button{};
    local.on_click = |x| => x + k; // 这一帧里的：行
    _ = local.on_click(1);
    b.on_click = |x| => x + 1; // 没捕获：行
    return |x| => x + k; // #error(S031): so it can't be returned
}

// Fn(T) $R 的 $R 从体来：体里有错时报那个错，不是“推不出类型”
fn mapped(f: Fn(?i32) $R) R { return f(1); }
fn body_error() void {
    _ = mapped(|v| => v + 1); // #error(S002): '+' needs numbers, found ?i32
    _ = mapped(|v| => nowhere); // #error(S001): unknown name 'nowhere'
    const picked = |x: i32| => x.missing; // #error(S012): missing
    _ = picked;
}
