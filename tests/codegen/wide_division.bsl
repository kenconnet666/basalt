// 每条记录依次给出同一位模式的 n、d、无符号商余、有符号商余。预期值由 Python 大整数独立计算。
import std.core.mem;
import std.io;

@inline(.never)
fn check(record: []const u8) bool {
    const n = mem.read(u128, record.ptr, .little);
    const d = mem.read(u128, record[16..].ptr, .little);
    if (n / d != mem.read(u128, record[32..].ptr, .little)) return false;
    if (n % d != mem.read(u128, record[48..].ptr, .little)) return false;
    const sn = #bit_cast(i128, n);
    const sd = #bit_cast(i128, d);
    if (sn / sd != mem.read(i128, record[64..].ptr, .little)) return false;
    if (sn % sd != mem.read(i128, record[80..].ptr, .little)) return false;
    return true;
}

pub fn main() void {
    var row: [96]u8 = undefined;
    const input = io.stdin();
    input.read_exact(row[0..4]) catch unreachable;
    const count = mem.read(u32, row[0..].ptr, .little);
    for _ in [0..count) {
        input.read_exact(&row) catch unreachable;
        if (!check(&row)) #panic("wrong quotient or remainder");
    }
    io.println($"checked {count}");
}
