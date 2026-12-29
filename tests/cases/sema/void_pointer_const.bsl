// 只读的一串给不了可写的 void *
extern fn memset(p: *anyopaque, byte: i32, n: usize) ?*anyopaque;

pub fn clear(s: []const u8) void {
    _ = memset(s.ptr, 0, s.len); // #error(S002): expected *anyopaque, found [*]const u8
}
