// 照会用的人写录终端的工具撞到的（2027-01-02）：小数的秒给了 from_secs，说旁边收小数的那一份（以前说用 as 转，小数就丢了）
import std.core.mem;
import std.core.time;
import std.thread;
import std.thread.tasks;

pub fn main() void {
    const left: f64 = 0.25;
    thread.sleep(.from_secs(left)); // #error(S002): expected u64, found f64 ('from_secs_f64' takes one with a fraction; 'as' would drop it)
    thread.sleep(time.Duration.from_ms(left)); // #error(S002): expected u64, found f64 (convert with 'as')
}

// 写网站生成器撞到的：选项和函数写反了（以前说 can't infer the type of 'f': give the literal a type）；RSS 里那种日期怎么写
pub fn together(pool: *tasks.Pool, a: mem.Allocator, xs: []const u32) []u32 {
    return tasks.parallel_map(pool, a, xs, .{}, |x: u32| => x * 2); // #error(S002): 'parallel_map' takes a function for 'f', found '.{}': its parameters are (pool, a, xs, f, opts)
}

pub fn published(d: time.DateTime, a: mem.Allocator) []const u8 {
    return d.to_http(a); // #error(S012): '$"{d.in_offset(0):EEE, dd MMM yyyy HH:mm:ss} GMT"'
}
