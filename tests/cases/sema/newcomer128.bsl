// 照新手写法撞到的（2027-01-02）：要的函数在它导出的子模块里，别去说“是某个类型的方法”
import std.io;

pub fn main() void {
    if (io.exists(io.blocking(), "x")) io.exit(3); // #error(S012): module 'io' has no 'exit': it's in 'io.process': write 'io.process.exit(…)'
}
