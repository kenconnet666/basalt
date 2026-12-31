// 写查死链、小 make、十六进制编辑器、zip 工具时撞上的写法：说清这里怎么写
import std.core.io;
import std.core.math;
import std.core.mem;
import std.http;
import std.io.fs;
import std.core.time;
import std.io as io2;
import std.io.path;

fn watched() void { _ = fs.watch("src"); } // #error(S012): is given out by 'std.io': 'import std.io.{Watcher,

fn slashes(a: mem.Allocator) void { _ = path.to_slash(a, "a\\b"); } // #error(S012): did you mean 'display'?

fn width(n: usize) u32 { return math.log2_int(n); } // #error(S012): it's a method of the number: 'n.ilog2(…)'

fn bits(n: usize) u32 { return n.bit_width(); } // #error(S012): did you mean 'bit_length'?

fn header(w: io.Writer) !void { try w.write_int(20 as u16, .little); } // #error(S012): Writer has no method 'write_int'; did you mean 'write_value'?
fn through(r: io.Reader, w: io.Writer) !u64 { return r.pipe(w); } // #error(S012): write 'io.copy(r, w)'

fn link(a: mem.Allocator, base: []const u8) ![]u8 { return http.urljoin(a, base, "../b"); } // #error(S012): did you mean 'join_url'?

pub fn main() void {
    _ = .{ watched, slashes, width, bits, header, link, dates };
}

// 日期的格式：写错的字母、strftime 的、不是日期的
fn dates(t: time.DateTime, d: time.Date, n: i32) void {
    io2.println($"{t:yyyy-MM-dd HH:mm} {d:MMM d}");
    io2.println($"{t:%H:%M}"); // #error(S002): '%H:%M' is strftime's: here it's ':HH:mm'
    io2.println($"{d:HH:mm}"); // #error(S029): this isn't a pattern for a date
    io2.println($"{n:yyyy}"); // #error(S002): 'yyyy' is a date's pattern, and this isn't a DateTime or a Date
    _ = d.days_since(d); // #error(S012): 'later - earlier'
}
