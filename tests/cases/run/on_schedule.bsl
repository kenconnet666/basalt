// 照点做的循环：sleep_until 睡到那一刻，干活花的时间不会越攒越晚；过了的马上回来。Duration 除以几、除以 Duration
// #output: sleep: 0 130 260 390
// #output: sleep_until: 0 100 200 450 450
// #output: 25ms 4 33.3ms
// #not: wasm32（事件循环）
import std.core.mem;
import std.core.time.{Duration, Instant};
import std.io;

const step = comptime Duration.from_ms(100);

fn ticks(fs: io.Io) !void {
    const work = Duration.from_ms(30);
    var begun = Instant.now();
    io.print("sleep:");
    for _ in [0..4) {
        io.print($" {begun.elapsed().ms()}");
        try fs.sleep(work);
        try fs.sleep(step);
    }
    begun = Instant.now();
    io.print("\nsleep_until:");
    for k in [0..5) {
        try fs.sleep_until(begun + step * k);
        io.print($" {begun.elapsed().ms()}");
        try fs.sleep(if (k == 2) work + Duration.from_ms(220) else if (k == 3) .from_ms(0) else work);
    }
    io.println("");
}

pub fn main() !void {
    var sim = io.SimIo.init(mem.c_allocator(), .{});
    defer sim.deinit();
    try sim.run(ticks, .{sim.io()});
    io.println($"{step / 4} {step / Duration.from_ms(25)} {step / 3:.1}");
}
