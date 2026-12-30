// 写电子表格内核时撞上的（2026-12-30）
import std.core.csv;
import std.core.fmt;
import std.core.mem;
import std.core.collections.{HashMap, List};
import std.io;

const Fault = enum { value, cycle };

// 几种之一：0 只能是 f64 的；catch、?? 右边是另一种
fn number(s: []const u8, known: ?f64) f64 | Fault {
    if (s.len == 0) return 0;
    if (s == "?") return known ?? Fault.cycle;
    return fmt.parse_float(f64, s) catch Fault.value;
}
fn either(on: bool) f64 | Fault { return if (on) 1 else Fault.value; }

fn visit(state: *HashMap(u32, enum { open, done })) void { _ = state; }

fn mistakes(a: mem.Allocator, w: io.Writer) !void {
    var state: HashMap(u32, enum { open, done }) = .{};
    defer state.deinit(a);
    visit(&state); // #error(S002): is written out in two places, and each is a type of its own; give it a name
    _ = a.list(u8); // #error(S012): it's 'List(T).init(a)'
    _ = a.map(u8, u8); // #error(S012): it starts empty, 'var m: HashMap(K, V) = .{};'
    var out = csv.Writer.init(w, .{}); // #error(S012): did you mean 'write_row'?
    _ = &out;
}

pub fn main() !void {
    _ = .{ number("1", null), either(true) };
    var row = List([]const u8).init(mem.c_allocator());
    defer row.deinit();
    row.append_slice(&.{ "a", "b,c" });
    try csv.write_row(io.stdout(), row.items);
    try mistakes(mem.c_allocator(), io.stdout());
}
