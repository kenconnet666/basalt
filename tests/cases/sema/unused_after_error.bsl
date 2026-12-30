// 下标的左边错了：里头用到的参数照样算用过，不连带报“没用过”
fn at(way: usize, s: usize) u64 {
    return rays[way][s]; // #error(S001): unknown name 'rays'
}

pub fn main() void { _ = at(1, 2); }
