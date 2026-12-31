// 写压测小工具时撞到的：std.core 的花括号里写了别处的模块、main 要分配器、睡到某一刻、几个分位数的叫法
import std.core.{cli, fmt}; // #error(S012): module 'std.core' has no 'cli': it's 'import std.io.process.cli'
import std.core.mem;
import std.core.time.{Duration, Instant};
import std.io;

fn worker(fs: io.Io, r: io.Reader) !void {
    try io.sleep_until(Instant.now()); // #error(S012): it's a method of Io: 'io.current().sleep_until(t)'
    try fs.sleep_until(Instant.now() + Duration.from_secs(1) / 20);
    _ = try r.discard_all(); // #error(S012): 'skip_all'
}

fn report(a: mem.Allocator, took: []const f64) void {
    const p99 = took.percentile(0.99); // #error(S012): 'quantile'
    const usual = took.average(); // #error(S012): 'mean'
    const text = fmt.alloc_print(a, $"{p99} {usual} {took.stddev() ?? 0:.2}");
    mem.free(a, text);
}

pub fn main(a: mem.Allocator) !void { // #error(S002): there's no allocator to be given, take one: 'const a = mem.c_allocator();'
    _ = .{ worker, report, stamps, firsts };
    _ = a;
}

// 编译期就知道的写法当场查（std 的 @checked）；读出来的那段下一次就没了的也认（std 的 @until_next_call）
import std.core.csv;
import std.core.regex;
import std.core.time;
import std.core.collections.{RawList};

fn stamps(a: mem.Allocator, now: time.DateTime) !void {
    _ = try now.to_text(a, "yyyy-mm-dd"); // #error(S035): 'mm' is minutes: a month is 'MM'
    _ = try now.to_text(a, "YYYY-MM-dd"); // #error(S035): a year is 'yyyy', in small letters
    _ = try now.date().to_text(a, "yyyy-MM-dd HH:mm"); // #error(S035): a Date has no time of day
    var re = try regex.compile(a, "([0-9]+"); // #error(S035): this '(' is never closed
    re.deinit();
}

fn firsts(a: mem.Allocator, from: io.Reader) !void {
    var r = csv.Reader.from_reader(a, from);
    defer r.deinit();
    var names: RawList([]const u8) = .{};
    defer names.deinit(a);
    while (try r.next()) |cells| { names.push(a, cells[0]); } // #error(S130): this keeps a piece of the buffer that 'next' reads into
}
