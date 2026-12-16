// 64 位 LEB128。写最短编码，读时允许链接器留下的零扩展或符号扩展。
// 与 LLVM Support/LEB128.h 的范围规则一致。截断或越界返回 null，游标停在已消费字节之后。
pub const Buffer = [10]u8;

pub fn encode_unsigned(out: *Buffer, value: u64) usize {
    var v = value;
    var n: usize = 0;
    while (v >= 128) {
        out[n] = #trunc(u8, v) | 0x80;
        n += 1;
        v >>= 7;
    }
    out[n] = v as u8;
    return n + 1;
}

pub fn encode_signed(out: *Buffer, value: i64) usize {
    var v = value;
    var n: usize = 0;
    while (true) {
        const low = #trunc(u8, v) & 0x7f;
        v >>= 7;
        if ((v == 0 and (low & 0x40) == 0) or (v == -1 and (low & 0x40) != 0)) {
            out[n] = low;
            return n + 1;
        }
        out[n] = low | 0x80;
        n += 1;
    }
}

fn decode(comptime signed: bool, bytes: []const u8, at: *usize) ?u64 {
    var value: u64 = 0;
    var shift: u8 = 0;
    while (at.* < bytes.len) {
        const byte = bytes[at.*];
        at.* += 1;
        const low = byte & 0x7f;
        if (shift < 63) {
            value |= (low as u64) << (shift as u6);
            shift += 7;
        } else if (shift == 63) {
            // 第十个字节只剩一位有效位，有符号数的高六位必须与符号相同。
            if (low != 0 and low != (if (signed) 0x7f else 1)) return null;
            value |= ((low & 1) as u64) << 63;
            shift = 64;
        } else {
            const negative = signed and (value >> 63) != 0;
            if (low != (if (negative) 0x7f else 0)) return null;
        }
        if ((byte & 0x80) == 0) {
            if (signed and shift < 64 and (low & 0x40) != 0) value |= ~(0 as u64) << (shift as u6);
            return value;
        }
    }
    return null;
}

pub fn decode_unsigned(bytes: []const u8, at: *usize) ?u64 {
    return decode(false, bytes, at);
}

pub fn decode_signed(bytes: []const u8, at: *usize) ?i64 {
    return #bit_cast(i64, decode(true, bytes, at) orelse return null);
}

test "LEB128：逐位边界、最短编码和正负数往返" {
    var buf: Buffer = undefined;
    for (0..64) |i| {
        const bit = (1 as u64) << (i as u6);
        const values = [_]u64{ bit - 1, bit, bit + 1, ~bit, ~(bit - 1) };
        for (values) |v| {
            var at: usize = 0;
            const n = encode_unsigned(&buf, v);
            #expect(decode_unsigned(buf[0..n], &at).? == v and at == n) catch |err| return err;
            const s = #bit_cast(i64, v);
            at = 0;
            const m = encode_signed(&buf, s);
            #expect(decode_signed(buf[0..m], &at).? == s and at == m) catch |err| return err;
        }
    }
    #expect(encode_unsigned(&buf, 624485) == 3 and buf[0..3] == "\xe5\x8e\x26") catch |err| return err;
    #expect(encode_signed(&buf, -624485) == 3 and buf[0..3] == "\x9b\xf1\x59") catch |err| return err;
    #expect(encode_signed(&buf, -64) == 1 and encode_signed(&buf, -65) == 2) catch |err| return err;
    #expect(encode_signed(&buf, 63) == 1 and encode_signed(&buf, 64) == 2) catch |err| return err;
}

test "LEB128：截断、超出 64 位和符号填充" {
    var at: usize = 0;
    #expect(decode_unsigned("\x80", &at) == null and at == 1) catch |err| return err;
    #expect(decode_signed("", &at) == null) catch |err| return err;
    var bytes = [_]u8{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 2, 0 };
    at = 0;
    #expect(decode_unsigned(&bytes, &at) == null and at == 10) catch |err| return err;
    bytes[9] = 1;
    at = 0;
    #expect(decode_signed(&bytes, &at) == null) catch |err| return err;
    bytes[9] = 0x80;
    at = 0;
    #expect(decode_unsigned(&bytes, &at).? == 0 and at == 11) catch |err| return err;
    bytes[10] = 1;
    at = 0;
    #expect(decode_unsigned(&bytes, &at) == null) catch |err| return err;
    bytes[9] = 0xff;
    bytes[10] = 0;
    at = 0;
    #expect(decode_signed(&bytes, &at) == null) catch |err| return err;
    bytes[10] = 0x7f;
    at = 0;
    #expect(decode_signed(&bytes, &at).? == #bit_cast(i64, (1 as u64) << 63) and at == 11) catch |err| return err;
}
