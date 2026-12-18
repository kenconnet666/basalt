// 双 ABI 的目标文件样例（早先对照验证用的写出器 selfhost/object/ 的测试，2026-12-17 删了）。两个编译单元用不同的函数验证合并后的地址。
extern fn object_external(value: i32) i32;

export fn object_branch(x: i32) i32 {
    const next = x +% 3;
    if (next < 0) return next;
    return object_external(next);
}

export fn object_second(x: i32) i32 {
    const next = x +% 3;
    if (next < 0) return next;
    return object_external(next);
}

export fn object_mix(small: i8, digit: u8, delta: i16, count: u16, offset: i32, mask: u32, big: i64, wide: u64) u64 {
    const total = (small as i64) +% (digit as i64) +% delta +% (count as i64) +% offset +% (mask as i64) +% big +% #bit_cast(i64, wide);
    return #bit_cast(u64, total) ^ 85;
}

export fn object_scope(seed: i32) i32 {
    var result = seed;
    if (seed != 0) {
        const first = seed +% 1;
        if (first > 0) {
            const child = first +% 4;
            result +%= child;
        } else result +%= first +% 4;
    } else result = 7;
    if (seed != 0) {
        const second = seed -% 2;
        result -%= second;
    }
    return result;
}

const Point = struct { x: i16, y: u16 };
const Cell = union(enum) { raw: u32, halves: [2]u16 };
const Packet = struct { kind: u8, serial: i32, samples: [3]i16, point: Point, cell: Cell };
extern fn object_packet_read(data: *const anyopaque) i32;

export fn object_record(x: i32) i32 {
    const packet = Packet{ .kind = 171, .serial = x, .samples = .{ 11, -22, 33 }, .point = .{ .x = -41, .y = 60000 }, .cell = .{ .raw = 0x12345678 } };
    return object_packet_read(&packet);
}
