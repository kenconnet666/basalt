// 写站点生成器、SQLite 浏览器、小 DNS 时随手写错的（2026-12-30）：没 import 的模块、别家的叫法
import std.core.collections.{List};
import std.core.random;
import std.core.mem;
import std.http;
import std.io;

const Post = struct { title: []const u8, day: u32 };

fn page(a: mem.Allocator, title: []const u8) []u8 { return html.escape(a, title); } // #error(S001): the module 'std.core.text.html' isn't imported here, add 'import std.core.text.html;'

fn newest(posts: []Post) void { posts.sort_by_desc(|p| => p.day); } // #error(S012): did you mean 'sort_by_key_desc'?

fn files(a: mem.Allocator) !void { _ = try io.fs.find_files(io.blocking(), a, "*.md"); } // #error(S012): did you mean 'glob'?

fn dice() random.Random { return random.Random.from_os(); } // #error(S012): Random has no function 'from_os': here it's written 'Random.init(io.random_seed())'

fn packet(s: io.UdpSocket, buf: []u8) !void { _ = try s.receive(io.blocking(), buf); } // #error(S012): did you mean 'recv_from'?

fn everywhere() io.Address { return io.Address.unspecified(80); } // #error(S012): did you mean 'any'?

fn routes() void { _ = http.Router; } // #error(S012): did you mean 'serve'?

fn header(w: *io.FileWriter) !void { try w.write_u16(1); } // #error(S012): FileWriter has no method 'write_u16'

pub fn main() void {
    _ = .{ page, newest, files, dice, packet, everywhere, routes, header };
}
