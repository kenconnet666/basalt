const limit: u32 = 40;
fn twice(x: u32) u32 {
    return x * 2;
}

pub fn main() void {
    _ = twice(limit);
}

fn bad() bool {
    return 1;
}
