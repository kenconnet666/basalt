// 第 84 份：配置放哪、锁文件、终端里上颜色
import std.core.collections.{HashMap, List};
import std.core.mem;
import std.core.text;
import std.core.time.{DateTime};
import std.http;
import std.http.websocket;
import std.io;
import std.io.path;
import std.io.terminal;

fn settings(a: mem.Allocator) ?[]u8 { return io.known_folder(a, "app"); } // #error(S012): 'io.path.app_dir(a, .config, "myapp")' is where a program keeps its files

fn cache(a: mem.Allocator) ?[]u8 { return path.user_cache_dir(a); } // #error(S012): did you mean 'app_dir'?

fn alone() void { _ = io.FileLock{}; } // #error(S012): an open file locks itself

fn late() void { io.println($"{terminal.red("late")}"); } // #error(S012): colors go through paint

fn scratch(a: mem.Allocator) !void { _ = try io.TempDir.init(a); } // #error(S012): what makes one is 'TempDir.create(a, prefix)'

fn talk(ws: *websocket.Conn) !void { try ws.send_text("hi"); } // #error(S012): did you mean 'WebSocket'?

fn shake(req: *http.Request) !void { _ = try websocket.accept(req); } // #error(S012): a request becomes one, 'var ws = try req.websocket();'

fn typed(out: *List(u8), c: u21) void { text.append_utf8(out, c); } // #error(S012): one character goes into a List(u8) by 'out.print($"{c:c}")'

fn moved(fs: io.Io) !void { try fs.rename("a.txt"); } // #error(S010): 'Io.rename' takes 2 arguments, got 1: its parameters are (from, to)

fn seen(t: DateTime) DateTime { return t.local(); } // #error(S012): did you mean 'to_local'?

fn show(c: u21) void { io.println($"{c}"); } // #error(S002): '{c:c}' prints the character, '{c:X}' its code point

fn fine(c: u21) void { io.println($"{c:c} {c:X} {c as u32}"); }

fn last_of(xs: []const u32) u32 {
    for x in xs {
        const last = x;
        if (last > 3) break;
    }
    return last; // #error(S001): unknown name 'last': the one above is seen only inside its own condition or block
}

fn seats() io.Semaphore { return .init(4); } // #error(S012): Semaphore has no 'init': it's made of its fields, '.{ .permits = … }'

fn sized(n: u64, x: f64) void {
    io.println($"{n:>10B}"); // #error(S002): '{fmt.bytes(n):>10}'
    io.println($"{x:.1%}"); // #error(S002): '{100 * x:.1}%'
}

fn tally(a: mem.Allocator, m: *HashMap([]const u8, u32)) void {
    m.count_up(a, "x"); // #error(S012): 'm.get_or_put(a, key, 0).* += 1'
    _ = m.get_or_put_with(a, "x"); // #error(S012): it's in two steps
    _ = m.most_common(10); // #error(S012): 'seq.of(m.iter()).order_by_desc(a, |e| => e.value).take(10)'
    _ = io.lines("a.txt"); // #error(S012): 'while (try in.take_line()) |line| { … }'
}

fn page(c: *http.Client) !usize {
    var res = try c.fetch("https://example.com", .{});
    defer res.deinit();
    return words_in(res.body); // #error(S002): (the body is still on its way: 'try res.read_all(a, 1 << 20)' takes it in, up to that many bytes)
}

fn words_in(s: []const u8) usize { return s.len; }

fn pushes(req: *http.Request) !void { _ = try req.stream_events(); } // #error(S012): 'respond_events'

fn logged(f: io.File, fs: io.Io) !void { try f.append(fs, "x"); } // #error(S012): it's opened for that

fn twice(n: usize) usize { return n * 2; }

fn said() []const u8 { return comptime $"{twice(4)} bytes"; } // 整段写了 comptime，洞里的调用也是现在就算

fn doubt(n: usize) []const u8 { return comptime $"{twice(n)} bytes"; } // #error(S028): 'n' is only known at run time

pub fn main() void {
    _ = .{ pushes, page, sized, tally, logged, said, doubt, settings, cache, alone, late, scratch, talk, shake, typed, moved, seen, show, fine, last_of, seats };
}
