// #fn_box（syntax.md 第 13.3 节）：要活得比当前函数长的 lambda——列出来的值按值拷进分配器要的上下文，#fn_free 还回去；
// 测试分配器查没放的
// #test
// #output: ok   存起来以后再调
// #output: ok   拷的是值
// #output: ok   要不到内存
// #output: ok   lambda 里的 #fn_box 和 lambda
// #output: 4 passed, 0 failed
import std.core.mem;
import std.core.testing;

const Button = struct {
    on_click: Fn(u32) u32 = undefined,
};

fn setup(a: mem.Allocator, b: *Button, base: u32, scale: u32) mem.Error!void {
    b.on_click = #fn_box(a, [base, scale] |x| => base + x * scale) catch |err| return err;
}

test "存起来以后再调" {
    const a = testing.allocator();
    var b = Button{};
    setup(a, &b, 100, 2) catch |err| return err;
    #expect(b.on_click(5) == 110) catch |err| return err;
    #expect(b.on_click(0) == 100) catch |err| return err;
    #fn_free(a, b.on_click);
}

test "拷的是值" {
    const a = testing.allocator();
    var n: u32 = 1;
    const f: Fn() u32 = #fn_box(a, [n] || => n * 10) catch |err| return err;
    n = 7;
    #expect(f() == 10) catch |err| { #fn_free(a, f); return err; };
    #fn_free(a, f);
}

test "要不到内存" {
    var buf: [8]u8 = undefined;
    var fb = mem.FixedBuffer.init(&buf);
    const label: []const u8 = "hello";
    const r: mem.Error!Fn() usize = #fn_box(fb.allocator(), [label] || => label.len);
    #expect_error(error.out_of_memory, r) catch |err| return err;
}

fn call_with(f: Fn(u32) u32, x: u32) u32 {
    return f(x);
}

test "lambda 里的 #fn_box 和 lambda" {
    const a = testing.allocator();
    const base: u32 = 40;
    // lambda 里 box 最外层的 base（从中间那层的上下文里拿值），box 起来的 lambda 里再套一个用它拷的值
    const r = call_with(|x| => {
        const f: Fn(u32) u32 = #fn_box(a, [base] |y| => call_with(|z| => z + base, y)) catch return 0;
        const value = f(x);
        #fn_free(a, f);
        return value;
    }, 2);
    #expect(r == 42) catch |err| return err;
}
