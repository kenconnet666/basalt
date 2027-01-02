// 原子操作要按自己的大小对齐：32 位 x86 上 u64 平常只按 4 对齐，没写 @align 的字段、变量给这个目标编的时候就报，不等它哪天
// 排歪了才停在那（2027-01-02：JSON-RPC 的请求号，别处的结构体长大了几个字节才露出来）。写了的、经指针的（看不出）不报
// #only: i686
var total: u64 = 0;

const Counter = struct { on: bool = false, n: u64 = 0, @align(8) m: u64 = 0, k: u32 = 0 };

fn bump(p: *u64) void { _ = #atomic_rmw(p, .add, 1, .acq_rel); }

pub fn main() void {
    var c = Counter{};
    _ = #atomic_rmw(&c.n, .add, 1, .acq_rel); // #error(S025): 'n' is only 4-byte aligned on this target, and an atomic operation on 8 bytes needs 8: declare it '@align(8) n: u64'
    _ = #atomic_rmw(&c.m, .add, 1, .acq_rel);
    _ = #atomic_rmw(&c.k, .add, 1, .acq_rel);
    _ = #atomic_load(&total, .acquire); // #error(S025): declare it '@align(8) total: u64'
    @align(8) var here: u64 = 0;
    bump(&here);
}
