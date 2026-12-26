//*
带缓冲的读写（docs/std.md 第 3.3 节）：包在一个 Writer / Reader 外面，缓冲区由调用方给（不分配）。只给一个线程用。

    var buf: [4096]u8 = undefined;
    var out = io.BufferedWriter.init(io.stdout(), &buf);
    try out.print($"{n} 项\n");
    try out.flush();                       // 用完要 flush，不然缓冲里的不会写出去

    var lines = io.BufferedReader.init(io.stdin(), &buf);
    var line_buf: [256]u8 = undefined;
    while (try lines.read_line(&line_buf)) |line| …
*//

import std.core.io.{Writer, Reader};
import std.core.fmt;
import std.core.mem;

pub const BufferedWriter = struct {
    inner: Writer,
    buf: []u8,
    len: usize = 0,

    pub fn init(inner: Writer, buf: []u8) BufferedWriter {
        return .{ .inner, .buf };
    }

    // 先放进缓冲，放不下时先把缓冲写出去；比整个缓冲还大的直接写给里面的
    pub fn write(self: *BufferedWriter, bytes: []const u8) !void {
        if (#unlikely(self.len + bytes.len > self.buf.len)) (try self.flush());
        if (bytes.len >= self.buf.len) return self.inner.write(bytes);
        mem.copy(self.buf[self.len..], bytes);
        self.len += bytes.len;
    }

    // 缓冲里的都写给里面的，再让里面的 flush（一路推到底）
    pub fn flush(self: *BufferedWriter) !void {
        if (self.len > 0) {
            const n = self.len;
            self.len = 0;
            try self.inner.write(self.buf[0..n]);
        }
        return self.inner.flush();
    }

    // out.print($"…")：同 Writer 的
    pub fn print(self: *BufferedWriter, s: fmt.Interp) !void {
        return #write(self, s);
    }

    // 当 Writer 用（交给收 io.Writer 的函数）
    pub fn writer(self: *BufferedWriter) Writer {
        return self as Writer;
    }
};

pub const BufferedReader = struct {
    inner: Reader,
    buf: []u8,
    start: usize = 0, // 缓冲里还没给出去的是 buf[start..end]
    end: usize = 0,

    pub fn init(inner: Reader, buf: []u8) BufferedReader {
        return .{ .inner, .buf };
    }

    // 先给缓冲里的；缓冲空了、要的又比整个缓冲大时直接从里面的读
    pub fn read(self: *BufferedReader, out: []u8) !usize {
        if (self.start == self.end) {
            if (out.len >= self.buf.len) return self.inner.read(out);
            if (!(try self.fill())) return 0;
        }
        const n = #min(out.len, self.end - self.start);
        mem.copy(out[0..n], self.buf[self.start .. self.start + n]);
        self.start += n;
        return n;
    }

    // 一个字节；读完了是 null
    pub fn read_byte(self: *BufferedReader) !?u8 {
        if (self.start == self.end and !(try self.fill())) return null;
        const b = self.buf[self.start];
        self.start += 1;
        return b;
    }

    // 读到 delim 为止（不含 delim，delim 读掉），放进 out，返回放了的那段；一个字节都没有就读完了是 null。
    // 比 out 长是 error.no_space（已经读掉的不退回）
    pub fn read_until(self: *BufferedReader, delim: u8, out: []u8) !?[]u8 {
        var n: usize = 0;
        while (true) {
            if (self.start == self.end and !(try self.fill())) {
                if (n == 0) return null;
                return out[0..n];
            }
            const avail = self.buf[self.start..self.end];
            const found = avail.index_of_byte(delim);
            const take = found ?? avail.len;
            if (n + take > out.len) return error.no_space;
            mem.copy(out[n .. n + take], avail[0..take]);
            n += take;
            self.start += take;
            if (found != null) {
                self.start += 1;
                return out[0..n];
            }
        }
    }

    // 一行（\n 结束，去掉行尾的 \r）；读完了是 null
    pub fn read_line(self: *BufferedReader, out: []u8) !?[]u8 {
        const line = (try self.read_until('\n', out)) ?? return null;
        if (line.len > 0 and line[^1] == '\r') return line[0..^1];
        return line;
    }

    // 当 Reader 用
    pub fn reader(self: *BufferedReader) Reader {
        return self as Reader;
    }

    // 缓冲空了：从里面的读一次；读完了是 false
    fn fill(self: *BufferedReader) !bool {
        self.start = 0;
        self.end = try self.inner.read(self.buf);
        return self.end > 0;
    }
};
