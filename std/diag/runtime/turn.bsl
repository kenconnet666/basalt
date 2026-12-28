//*
几个线程一起出事（同一个数据竞争、同一处断言）时，一次只让一个写报告：不然几份调用栈一行行混在一起，哪行是谁的都看不出来。
先到的写完进程就退了；跑测试时 panic 只算那条测试失败、进程接着跑，写完放开，下一个接着写。
*//
import builtin;

extern fn Sleep(ms: u32) void;
extern fn usleep(us: u32) i32;

threadlocal var mark: u8 = 0; // 每个线程自己的一个地址，当它的名字用
var writer: usize = 0; // 谁在写；0 是没人

/// 轮到这个线程写了才返回。已经在写的（写着写着自己又崩了）直接过；拿着的那个卡住了，等几秒就照旧写：乱一点好过什么都没有
pub fn take() void {
    if (builtin.os == .wasi) return; // 没有线程
    const me = #int_from_ptr(&mark);
    for _ in [0..500) {
        const had = #atomic_cmpxchg(&writer, 0, me, .acquire, .relaxed) ?? return;
        if (had == me) return;
        if (builtin.os == .windows) Sleep(10) else _ = usleep(10_000);
    }
}

pub fn pass() void {
    #atomic_store(&writer, 0, .release);
}
