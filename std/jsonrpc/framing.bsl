//*
分帧：一条 JSON-RPC 消息在字节流里怎么切开。两种：
- content_length：LSP 的写法，`Content-Length: N\r\n` 这样的头、空行、N 个字节的正文（别的头，比如 Content-Type，跳过）；
- newline：MCP 的 stdio 写法，一行一条（正文里没有换行；\r\n 也认，空行跳过）。

    var r = framing.Reader{ .r = stdin };
    // 用完后调用 r.deinit(a)，提前返回也要释放。
    while (try r.next(a, .content_length)) |body| … body …   // body 在下一次 next 以前有效
    try framing.write(w, .content_length, body);
*//

import std.io;
import std.core.mem;
import std.core.fmt;
import std.core.collections.{List};

pub const Framing = enum { content_length, newline };

// bad_header：头写错了（没有 Content-Length、长度不是数）；too_big：一条超过上限；end_of_stream：一条读到一半流就完了
pub const Error = error{ read_failed, bad_header, too_big, end_of_stream, out_of_memory };

// 带缓冲的读：一次从底下读一块，按帧切开
pub const Reader = struct {
    r: io.Reader,
    buf: List(u8) = .{},
    start: usize = 0,     // buf 里还没交出去的从这里起
    max: usize = 64 << 20, // 一条消息的上限

    pub fn deinit(self: *Reader, a: mem.Allocator) void {
        self.buf.deinit(a);
    }

    // 下一条消息的正文（指着缓冲里，下一次 next 以前有效）；流完了（不在一条的中间）是 null
    pub fn next(self: *Reader, a: mem.Allocator, framing: Framing) Error!?[]const u8 {
        self.compact(a) catch return error.out_of_memory;
        if (framing == .newline) {
            while (true) {
                const line = (self.line(a) catch |err| return err) orelse return null;
                if (line.len > 0) return line;
            }
        }
        var length: ?usize = null;
        var any = false;
        while (true) {
            const maybe = self.line(a) catch |err| return err;
            if (maybe == null) {
                if (any) return error.end_of_stream;
                return null;
            }
            const line = maybe.?;
            if (line.len == 0) {
                if (!any) continue; // 消息之间多出来的空行
                break;
            }
            any = true;
            if (starts_with_lower(line, "content-length:")) {
                const n = fmt.parse_int(usize, trim(line[15..]), 10) catch return error.bad_header;
                length = n;
            }
        }
        const n = length orelse return error.bad_header;
        if (n > self.max) return error.too_big;
        while (self.buf.items.len - self.start < n) {
            if (!(self.fill(a) catch |err| return err)) return error.end_of_stream;
        }
        const body = self.buf.items[self.start .. self.start + n];
        self.start += n;
        return body;
    }

    // 下一行（不含 \r\n / \n），往后挪；流完了时缓冲里剩下没换行的一段也算一行，什么都不剩是 null
    fn line(self: *Reader, a: mem.Allocator) Error!?[]const u8 {
        var scanned = self.start;
        while (true) {
            const items = self.buf.items;
            var i = scanned;
            while (i < items.len) : (i += 1) {
                if (items[i] == '\n') {
                    var end = i;
                    if (end > self.start and items[end - 1] == '\r') end -= 1;
                    const out = items[self.start..end];
                    self.start = i + 1;
                    return out;
                }
            }
            scanned = items.len;
            if (scanned - self.start > self.max) return error.too_big;
            if (!(self.fill(a) catch |err| return err)) {
                if (self.start == self.buf.items.len) return null;
                const out = self.buf.items[self.start..];
                self.start = self.buf.items.len;
                return out;
            }
        }
    }

    // 从底下再读一块进缓冲；底下读完了返回 false
    fn fill(self: *Reader, a: mem.Allocator) Error!bool {
        var chunk: [4096]u8 = undefined;
        const n = self.r.read(chunk[0..]) catch return error.read_failed;
        if (n == 0) return false;
        self.buf.append_slice(a, chunk[0..n]) catch return error.out_of_memory;
        return true;
    }

    // 交出去的部分不留：都交完了就清空，攒得多了把剩下的挪到新的缓冲里（之前交出去的正文到这里失效）
    fn compact(self: *Reader, a: mem.Allocator) mem.Error!void {
        if (self.start == self.buf.items.len) {
            self.buf.clear();
            self.start = 0;
        } else if (self.start > 1 << 16) {
            var fresh: List(u8) = .{};
            fresh.append_slice(a, self.buf.items[self.start..]) catch |err| return err;
            self.buf.deinit(a);
            self.buf = fresh;
            self.start = 0;
        }
    }
};

// 写一条：按分帧加上头或者换行，再 flush（对面等着这一条：标准输出接到管道时 C 的 stdio 整块缓冲）。
// 一行一条时正文里的换行（\r、\n）写成空格：合法的 JSON 里它们只能是记号之间的空白（字符串里的要转义），换掉意思不变，
// 正文怎么拼出来的（多行的字面量、别人给的 Raw）都不会把一条拆成几行
pub fn write(w: io.Writer, framing: Framing, body: []const u8) io.Error!void {
    if (framing == .content_length) {
        w.print($"Content-Length: {body.len}\r\n\r\n") catch |err| return err;
        w.write(body) catch |err| return err;
    } else {
        var from: usize = 0;
        for (body, 0..) |c, i| {
            if (c == '\n' or c == '\r') {
                w.write(body[from..i]) catch |err| return err;
                w.write(" ") catch |err| return err;
                from = i + 1;
            }
        }
        w.write(body[from..]) catch |err| return err;
        w.write("\n") catch |err| return err;
    }
    return w.flush();
}

fn trim(s: []const u8) []const u8 {
    var a: usize = 0;
    var b = s.len;
    while (a < b and (s[a] == ' ' or s[a] == '\t')) a += 1;
    while (b > a and (s[b - 1] == ' ' or s[b - 1] == '\t')) b -= 1;
    return s[a..b];
}

// s 开头不分大小写是 prefix（prefix 写小写）
fn starts_with_lower(s: []const u8, prefix: []const u8) bool {
    if (s.len < prefix.len) return false;
    for (prefix, 0..) |c, i| {
        const x = s[i];
        const l = if (x >= 'A' and x <= 'Z') x + 32 else x;
        if (l != c) return false;
    }
    return true;
}

import std.core.testing;

test "content_length：两条、别的头跳过、头的名字不分大小写、流完了是 null" {
    const a = testing.allocator();
    var src = io.BytesReader.init("Content-Length: 7\r\nContent-Type: application/json\r\n\r\n{\"a\":1}content-length:2\r\n\r\n[]");
    var r = Reader{ .r = src.reader() };
    const failed_with: ?anyerror = finish: {
        const one = (r.next(a, .content_length) catch |err| break :finish err) orelse break :finish error.missing;
        #expect(one == "{\"a\":1}") catch |err| break :finish err;
        const two = (r.next(a, .content_length) catch |err| break :finish err) orelse break :finish error.missing;
        #expect(two == "[]") catch |err| break :finish err;
        #expect((r.next(a, .content_length) catch |err| break :finish err) == null) catch |err| break :finish err;
        break :finish null;
    };
    r.deinit(a);
    if (failed_with) |failure| return failure;
}

test "newline：一行一条，\\r\\n 和空行，最后一行没有换行也算" {
    const a = testing.allocator();
    var src = io.BytesReader.init("{\"x\":1}\r\n\n{\"y\":2}\n{\"z\":3}");
    var r = Reader{ .r = src.reader() };
    const failed_with: ?anyerror = finish: {
        #expect(((r.next(a, .newline) catch |err| break :finish err) orelse "") == "{\"x\":1}") catch |err| break :finish err;
        #expect(((r.next(a, .newline) catch |err| break :finish err) orelse "") == "{\"y\":2}") catch |err| break :finish err;
        #expect(((r.next(a, .newline) catch |err| break :finish err) orelse "") == "{\"z\":3}") catch |err| break :finish err;
        #expect((r.next(a, .newline) catch |err| break :finish err) == null) catch |err| break :finish err;
        break :finish null;
    };
    r.deinit(a);
    if (failed_with) |failure| return failure;
}

test "坏的头、太大、读到一半就完了" {
    const a = testing.allocator();
    var bad = io.BytesReader.init("Content-Type: x\r\n\r\n{}");
    var r1 = Reader{ .r = bad.reader() };
    #expect_error(error.bad_header, r1.next(a, .content_length)) catch |err| { r1.deinit(a); return err; };
    var big = io.BytesReader.init("Content-Length: 100\r\n\r\n{}");
    var r2 = Reader{ .r = big.reader(), .max = 10 };
    #expect_error(error.too_big, r2.next(a, .content_length)) catch |err| { r2.deinit(a); r1.deinit(a); return err; };
    var cut = io.BytesReader.init("Content-Length: 10\r\n\r\n{}");
    var r3 = Reader{ .r = cut.reader() };
    #expect_error(error.end_of_stream, r3.next(a, .content_length)) catch |err| { r3.deinit(a); r2.deinit(a); r1.deinit(a); return err; };
    r3.deinit(a);
    r2.deinit(a);
    r1.deinit(a);
}

test "写：两种分帧再读回来；一行一条时正文里的换行写成空格" {
    const a = testing.allocator();
    var buf: List(u8) = .{};
    var out = io.ListWriter{ .list = &buf, .a };
    write(out.writer(), .content_length, "{\"id\":1}") catch |err| { buf.deinit(a); return err; };
    write(out.writer(), .content_length, "{\"id\":2}") catch |err| { buf.deinit(a); return err; };
    var src = io.BytesReader.init(buf.items);
    var r = Reader{ .r = src.reader() };
    #expect(((r.next(a, .content_length) catch |err| { r.deinit(a); buf.deinit(a); return err; }) orelse "") == "{\"id\":1}") catch |err| { r.deinit(a); buf.deinit(a); return err; };
    #expect(((r.next(a, .content_length) catch |err| { r.deinit(a); buf.deinit(a); return err; }) orelse "") == "{\"id\":2}") catch |err| { r.deinit(a); buf.deinit(a); return err; };

    // 一行一条：正文里的换行写成空格，还是一条
    var lines: List(u8) = .{};
    var lw = io.ListWriter{ .list = &lines, .a };
    write(lw.writer(), .newline, "{\"a\":\r\n 1,\n\"b\":2}") catch |err| { lines.deinit(a); r.deinit(a); buf.deinit(a); return err; };
    write(lw.writer(), .newline, "{\"id\":3}") catch |err| { lines.deinit(a); r.deinit(a); buf.deinit(a); return err; };
    var src2 = io.BytesReader.init(lines.items);
    var r2 = Reader{ .r = src2.reader() };
    const failed_with: ?anyerror = finish: {
        #expect(((r2.next(a, .newline) catch |err| break :finish err) orelse "") == "{\"a\":   1, \"b\":2}") catch |err| break :finish err;
        #expect(((r2.next(a, .newline) catch |err| break :finish err) orelse "") == "{\"id\":3}") catch |err| break :finish err;
        break :finish null;
    };
    r2.deinit(a);
    lines.deinit(a);
    r.deinit(a);
    buf.deinit(a);
    if (failed_with) |failure| return failure;
}
