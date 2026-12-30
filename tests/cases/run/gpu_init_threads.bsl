// 没有能用的显卡驱动时，几个线程一起反复试着建设备：都好好地失败。以前失败时把 Vulkan 的加载器卸了两回，
// 另一个线程正用着的那份跟着没了，偶尔整个进程崩掉（CI 的 Windows 上碰到的，2026-12-30）。有没有加载器、有没有显卡都能跑
// #not: wasm32（没有线程）
// #output: done
import std.gpu;
import std.heap;
import std.io;
import std.thread;

fn again() void {
    for _ in [0 as u32..20) {
        var d = gpu.Device.init(heap.gpa()) catch continue;
        d.deinit();
    }
}

pub fn main() !void {
    try io.process.set_env("VK_DRIVER_FILES", "nothing.json"); // 加载器照它找驱动：一个都没有
    try io.process.set_env("VK_ICD_FILENAMES", "nothing.json");
    var ts: [4]thread.Thread(void) = undefined;
    for *t in &ts { t.* = try thread.spawn(heap.gpa(), .{}, again, .{}); }
    for *t in &ts { t.join(); }
    io.println("done");
}
