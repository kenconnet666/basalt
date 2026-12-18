// Windows 的几样共用的（同 posix.bsl 之于 POSIX）：只给 *.windows.bsl 用，别的目标上不调就不链接

// UTF-8 → UTF-16 写进 dest、结尾补 0（W 系列的接口要的）；放不下、不是合法的 UTF-8（MB_ERR_INVALID_CHARS）是 null。
// UTF-16 的码元不比 UTF-8 的字节多：要分配时给 s.len + 1 个总够
pub fn wide_z(dest: []u16, s: []const u8) ?[:0]u16 {
    if (dest.len == 0 or s.len > 0x7fffffff) return null;
    var n: usize = 0;
    if (s.len != 0) {
        const cap = #min(dest.len - 1, 0x7fffffff);
        const got = MultiByteToWideChar(65001, 8, s.ptr, s.len as i32, dest.ptr, cap as i32);
        if (got <= 0) return null;
        n = got as usize;
    }
    dest[n] = 0;
    return dest[0..n] as [:0]u16;
}

extern fn MultiByteToWideChar(cp: u32, flags: u32, src: [*]const u8, n: i32, dst: [*]u16, cap: i32) i32;
