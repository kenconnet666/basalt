// 两个线程轮流更新同名的线程局部量。跨线程结果只在 join 后读取。
import std.thread;
import std.io;
import std.core.mem;
import .reference;

const Totals = struct { first: u32, next: u32 };
var totals: Totals = .{ .first = 0, .next = 0 };
var key: []const u8 = "";

@inline(.never)
fn worker() void {
    totals.first = reference.bump(1);
    totals.next = reference.bump(2);
}

@inline(.never)
fn matches(input: []const u8) bool {
    return input == "A\x00雪" and input != "A\x00冰";
}

@inline(.never)
fn remember(input: []const u8) bool {
    if (key.len == 0) key = input;
    return key == input;
}

@inline(.never)
fn from_import() u32 {
    const p = &reference.shared_value;
    p.* += reference.delta;
    return reference.shared_value;
}

pub fn main() anyerror!void {
    if (reference.bump(6) != 16) return error.initial;
    var t = thread.spawn(mem.c_allocator(), .{}, worker, .{}) catch |err| return err;
    t.join();
    if (totals.first != 11 or totals.next != 13 or reference.bump(1) != 17) return error.tls;
    if (from_import() != 42 or reference.shared_value != 42) return error.imported;
    var bytes = [_]u8{ 65, 0, 0xe9, 0x9b, 0xaa };
    if (!matches(&bytes) or matches("A") or matches("")) return error.bytes;
    bytes[4] = 0xab;
    if (matches(&bytes)) return error.suffix;
    if (!remember("雪\n") or remember("雪") or !remember("雪\n")) return error.saved;
    io.println($"storage {totals.first} {totals.next} {reference.shared_value} {key.len}");
}
