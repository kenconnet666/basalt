// #fn_box（syntax.md 第 13.3 节）：要活得比当前函数长的 lambda——列出来的值按值拷进分配器要的上下文，#fn_free 还回去；
// 测试分配器查没放的；分配失败停下（同 mem.create）
// #test
// #output: ok   存起来以后再调
// #output: ok   拷的是值
// #output: ok   lambda 里的 #fn_box 和 lambda
// #output: ok   交给可空的回调字段；参数的类型都写了的不用外面给
// #output: 4 passed, 0 failed
import std.core.mem;
import std.core.testing;

const Button = struct {
    on_click: Fn(u32) u32 = undefined,
};

fn setup(a: mem.Allocator, b: *Button, base: u32, scale: u32) void {
    b.on_click = #fn_box(a, [base, scale] |x| => base + x * scale);
}

test "存起来以后再调" {
    const a = testing.allocator();
    var b = Button{};
    setup(a, &b, 100, 2);
    try #expect(b.on_click(5) == 110);
    try #expect(b.on_click(0) == 100);
    #fn_free(a, b.on_click);
}

test "拷的是值" {
    const a = testing.allocator();
    var n: u32 = 1;
    const f: Fn() u32 = #fn_box(a, [n] || => n * 10);
    defer #fn_free(a, f);
    n = 7;
    try #expect(f() == 10);
}

fn call_with(f: Fn(u32) u32, x: u32) u32 {
    return f(x);
}

test "lambda 里的 #fn_box 和 lambda" {
    const a = testing.allocator();
    const base: u32 = 40;
    // lambda 里 box 最外层的 base（从中间那层的上下文里拿值），box 起来的 lambda 里再套一个用它拷的值
    const r = call_with(|x| => {
        const f: Fn(u32) u32 = #fn_box(a, [base] |y| => call_with(|z| => z + base, y));
        const value = f(x);
        #fn_free(a, f);
        return value;
    }, 2);
    try #expect(r == 42);
}

const Maybe = struct { on_click: ?Fn(u32) u32 = null };

test "交给可空的回调字段；参数的类型都写了的不用外面给" {
    const a = testing.allocator();
    const base: u32 = 40;
    const m = Maybe{ .on_click = #fn_box(a, [base] |x| => x + base) };
    const f = #fn_box(a, [base] |x: u32| => x * base);
    defer #fn_free(a, f);
    try #expect(m.on_click.!(2) == 42 and f(2) == 80);
    if (m.on_click) |g| #fn_free(a, g);
}
