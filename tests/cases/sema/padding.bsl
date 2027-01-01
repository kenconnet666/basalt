// 带填充的结构体当字节读（S127）：对齐空出来的几个字节没人写过，校验和、文件、比较都会带上它
import std.core.hash.{crc32};
import std.core.mem;
import std.io;

const Header = struct { len: u32, stamp: u64, kind: u8 };
const Tight = struct { len: u32, pad: u32 = 0, stamp: u64 };
const Tail = struct { stamp: u64, kind: u8 };
const Nested = struct { id: u64, rows: [2]Tail };
@layout(.packed)
const Packed = struct { len: u32, stamp: u64 };

fn sum(h: *const Header) u32 {
    return crc32(mem.as_bytes(h)[4..]); // #error(S127): Header has 4 bytes of padding before 'stamp', which nothing ever writes
}

pub fn save(f: io.File, h0: Header, tails: []const Tail) !void {
    const fs = io.blocking();
    var h = h0;
    try f.read_exact_at(fs, mem.as_bytes(&h), 0); // 读进来：不说
    try f.write_at(fs, mem.as_bytes(&h), 0); // #error(S127): 4 bytes of padding before 'stamp'
    const t = Tight{ .len = 1, .stamp = 2 };
    const p = Packed{ .len = 1, .stamp = 2 };
    const n = Nested{ .id = 1, .rows = .{ tails[0], tails[1] } };
    _ = crc32(mem.as_bytes(&t)) ^ crc32(mem.as_bytes(&p)) ^ sum(&h); // 没有填充的
    _ = crc32(mem.as_bytes(tails)); // #error(S127): Tail has 7 bytes of padding after 'kind'
    _ = crc32(mem.as_bytes(&n)); // #error(S127): Tail has 7 bytes of padding after 'kind'
    @allow(.padding)
    const known = crc32(mem.as_bytes(&h));
    _ = known;
}

// #not: 32bit（对齐小一半，空出来的字节数不一样；放在最后：上面的行号不变）
