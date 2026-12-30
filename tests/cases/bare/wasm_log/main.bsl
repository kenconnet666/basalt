// 网页里用 std.diag 的日志：同一个文件夹里还有原生的调试器、运行时，不会跟着编进来（以前和 std.wasm.rt 各定义一份、链不过）
// #targets: wasm32-none, wasm64-none
// #output: 3 rows
import std.diag.log;
import std.io;

pub fn main() void {
    const rows: i32 = 3;
    log.info($"{rows} rows");
    log.warn("slow"); // 日志进标准错误：页面放到控制台的对应级别
    io.println($"{rows} rows");
}
