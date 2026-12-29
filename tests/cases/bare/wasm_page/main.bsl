// 网页里的模块：extern fn 由页面给（和标准库自己的对数 log 同名也不撞）、export fn 页面调（宿主 tools/ci/wasm_run.mjs 当页面）；
// std.io 的打印、std.core.time 的钟、heap.gpa()、字符串当键的表都和平常一样写
// #targets: wasm32-none, wasm64-none
// #output: page says: hi from basalt
// #output: 21 doubled is 42, e is 2.718
// #output: the page asked for 3: 9
// #output: clock true, year true
import std.core.collections.{HashMap};
import std.core.time;
import std.heap;
import std.io;

extern fn page_double(x: i32) i32;
extern "env" fn log(text: [*]const u8, len: usize) void;

export fn page_square(x: i32) i32 {
    var seen = HashMap([]const u8, i32){};
    defer seen.deinit(heap.gpa());
    for w in "a b a c b a".split(" ") { seen.get_or_put(heap.gpa(), w, 0).* += 1; }
    return x * x + seen.get("a").! - 3;
}

pub fn main() void {
    const t = time.Instant.now();
    const said = "hi from basalt";
    log(said.ptr, said.len);
    io.println($"21 doubled is {page_double(21)}, e is {#exp(1.0 as f64):.3}");
    page_calls_back();
    io.println($"clock {t.elapsed().ns < 60_000_000_000}, year {time.DateTime.now_utc().date().year >= 2026}");
}

extern fn page_calls_back() void;
