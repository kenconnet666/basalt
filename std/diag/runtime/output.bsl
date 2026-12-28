// 宿主运行时的诊断文本。错误返回和 panic 也会发生在内存不足时，这里只用栈上的缓冲，
// 不依赖分配器、插值、错误联合或日志。普通文本满了就分段写；panic 消息由调用方限制长度。
import .streams;

pub const Buffer = struct {
    bytes: [512]u8 = undefined,
    len: usize = 0,
    stdout: bool = false,

    pub fn flush(self: *Buffer) void {
        if (self.len == 0) return;
        if (self.stdout) streams.write_stdout(&self.bytes, self.len) else streams.write_stderr(&self.bytes, self.len);
        self.len = 0;
    }

    pub fn byte(self: *Buffer, c: u8) void {
        if (self.len == self.bytes.len) self.flush();
        self.bytes[self.len] = c;
        self.len += 1;
    }

    pub fn text(self: *Buffer, s: []const u8) void {
        for c in s { self.byte(c); }
    }

    pub fn string(self: *Buffer, s: [*:0]const u8) void {
        var i: usize = 0;
        while (s[i] != 0) : (i += 1) self.byte(s[i]);
    }

    pub fn signed_number(self: *Buffer, value: i64) void {
        if (value < 0) self.byte('-');
        self.number(if (value < 0) (0 as u64) -% #bit_cast(u64, value) else value as u64);
    }

    pub fn number(self: *Buffer, value: u64) void {
        var digits: [20]u8 = undefined;
        var i: usize = digits.len;
        var n = value;
        while (true) {
            i -= 1;
            digits[i] = '0' + #trunc(u8, n % 10);
            n /= 10;
            if (n == 0) break;
        }
        self.text(digits[i..]);
    }

    /// 数（size 个字节的）是 debug 档填的记号时接着说一句：0xdd 是放掉了的内存（std.heap 放回的块），0xaa 是还没给过值的。
    /// 指针、长度这样 8 个字节的只看高的 4 个：常常是加了个偏移才用的
    pub fn mark(self: *Buffer, value: u64, size: usize) void {
        if (size == 0 or size > 8) return;
        const top = if (size == 8) value >> 32 else value;
        const ones: u64 = 0x0101_0101_0101_0101 >> (64 - #min(size, 4) * 8) as u6;
        if (top == ones * 0xdd) self.text(" (0xdd…: read from memory that was already freed)")
        else if (top == ones * 0xaa) self.text(" (0xaa…: read from memory nothing was put in yet, 'undefined')");
    }

    pub fn hex(self: *Buffer, value: u64) void {
        self.text("0x");
        var digits: [16]u8 = undefined;
        var i: usize = digits.len;
        var n = value;
        while (true) {
            i -= 1;
            digits[i] = "0123456789abcdef"[#trunc(usize, n & 15)];
            n >>= 4;
            if (n == 0) break;
        }
        self.text(digits[i..]);
    }

    pub fn end_z(self: *Buffer) [*:0]const u8 {
        self.bytes[#min(self.len, self.bytes.len - 1)] = 0;
        return &self.bytes as [*]u8 as [*:0]u8;
    }
};
