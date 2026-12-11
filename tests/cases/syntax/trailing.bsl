// 规格 G 5.9、L 9.1：尾随闭包要和 ) 在同一行；{ .名字 = … } 是初始化（规格 G 5.6）；|参数| 后面紧跟 { 才是尾随块，不然 | 是按位或
fn a() void {
    const b = Box(u32){ .value = 1, .next = null };
    Flex(.{}) {
        Text("同一行：尾随闭包");
    }
    parallel_for(n, 64) |b, e| {
        work(b, e);
    }
    bench.loop() |_| {
        work();
    }
    const flags = mode() | wide | 1; // 配对的 | 后面不是 {：按位或，不是尾随块
    const pick = choose(flags) |.{ .a, .b }| {
        use(a, b);
    };
    f()
    { // #error(P001): expected ';'
        g();
    }
}
