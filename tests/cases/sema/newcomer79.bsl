// 写压测工具时撞上的（2026-12-30）
import std.http;
import std.core.time;
import std.io;

fn answer(req: *http.Request) !void {
    if (req.path() == "/slow") try io.sleep(.from_ms(50)); // #error(S012): 'io.current().sleep(d)'
    try req.respond(200, "ok"); // #error(S002): expected []const Header, found
}

fn draw(at: u32, wide: u32 = 1, name: []const u8 = "") void { _ = .{ at, wide, name }; }

fn room(T: type, total: u32 = 0) T { return total as T; }

fn when() time.Date { return .init(2026, 12, 31); } // #error(S012): it's '.of(…)' here

pub fn main() !void {
    _ = room(12, 2); // #error(S018): a type was expected here
    const title: []const u8 = "x";
    draw(1, title); // #error(S002): expected u32, found []const u8
    draw(1, true); // #error(S002): expected u32, found bool
    _ = io.with_timeout(io.current(), .from_secs(1), || => 1) catch 0; // #error(S010): 'a' is where its memory comes from
    _ = answer;
}

fn either(x: u128 | u64) void { _ = x; }

fn unclear(n: u32) void { either(n); } // #error(S002): found u32

fn checked(s: []const u8) bool { return s.is_utf8(); } // #error(S012): 'text.first_invalid(s) == null'
