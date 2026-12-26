// 要指着一项的指针（C 的 T * 参数在这边都是它）、给了 xs.ptr（[*]T）或者切片：说怎么转
fn sum(xs: ?*const f32, n: usize) f32 {
    _ = n;
    return if (xs) |p| p.* else 0;
}

fn fill(out: *u32, n: usize) void {
    out.* = n as u32;
}

pub fn main() void {
    const xs = [_]f32{ 1, 2, 3 };
    const s: []const f32 = &xs;
    _ = sum(s.ptr, s.len); // #error(S002): expected *const f32, found [*]const f32 (that points to one item, as a C 'T *' does here: write 's.ptr as *const f32')
    _ = sum(s, s.len); // #error(S002): write 's.ptr as *const f32'
    var out: [4]u32 = undefined;
    const t: []u32 = &out;
    fill(t.ptr, 4); // #error(S002): write 't.ptr as *u32'
    fill(&out[0], 4);
    fill(t.ptr as *u32, 4);
    _ = sum(null, 0);
}
