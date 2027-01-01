// 按块喂压缩函数（SHA-1、SHA-2 的 32 位和 64 位那两族共用）：先把 buf 里剩的那块凑满压掉，剩下的整块一起交给 compress
//（一到多块：能两块一起算的自己分），
// 剩下不满一块的留在 buf（块长就是 buf 的长度：64 或 128）
import std.core.mem;

pub fn absorb(H: type, h: *H, buf: []u8, buf_len: *usize, data: []const u8, compress: *fn (*H, []const u8) void) void {
    const block = buf.len;
    var p = data;
    if (buf_len.* > 0) {
        const n = #min(block - buf_len.*, p.len);
        mem.copy(buf[buf_len.* .. buf_len.* + n], p[0..n]);
        buf_len.* += n;
        p = p[n..];
        if (buf_len.* < block) return;
        compress(h, buf);
        buf_len.* = 0;
    }
    const whole = p.len - p.len % block;
    if (whole != 0) compress(h, p[0..whole]);
    p = p[whole..];
    mem.copy(buf[0..p.len], p);
    buf_len.* = p.len;
}
