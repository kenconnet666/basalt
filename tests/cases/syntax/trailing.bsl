// 规格 G 5.9、L 9.1：尾随闭包要和 ) 在同一行；{ .名字 = … } 是初始化（规格 G 5.6）
// #batch: 4
fn a() void {
    const b = Box(u32){ .value = 1, .next = null };
    Flex(.{}) {
        Text("同一行：尾随闭包");
    }
    parallel_for(n, 64) |b, e| {
        work(b, e);
    }
    bench.loop() |_| work();
    f()
    { // #error(P001): expected ';'
        g();
    }
}
