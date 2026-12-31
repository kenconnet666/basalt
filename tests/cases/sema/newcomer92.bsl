// 新手写对账单撞到的：十进制拿 #round 取整、浮点单向取整
fn cents(x: d128) u64 { return #round(x * 100) as u64; } // #error(S002): '#round' takes a float, found d128 (a decimal has 'x.round_to(0)' (2 keeps two digits after the point))
fn down(x: d64) d64 { return #floor(x); } // #error(S002): a decimal has 'x.floor_to(0)'
fn root(x: d64) d64 { return #sqrt(x); } // #error(S002): '#sqrt' takes a float, found d64 (convert with 'as f64')

pub fn main() void {
    _ = cents(1.5);
    _ = down(1.5);
    _ = root(4);
}
