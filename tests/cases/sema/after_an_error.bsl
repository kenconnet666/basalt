// 别处写错了，用着它的地方不跟着说假话：错误的种类说不准的不核对，推不出 lambda 的类型也不提
import std.io;

fn Holder(T: type) type { return struct { x: T, pub fn get(self: *const Self) !T { return self.x; } }; }

const Row = struct { n: u32, m: Missing }; // #error(S001): unknown type 'Missing'

fn lend(p: *const Holder(Row), n: u32) !u32 {
    const row = p.get() catch return error.none_left;
    if (row.m == n) return error.too_many;
    return row.m;
}

const Pool = struct { n: u32 };
const Shared = Pool.of(u32); // #error(S012): Pool has no function 'of'

fn use(p: *const Shared) void { _ = p; } // 不说 Shared 不是类型，也不说它该写成 shared

pub fn main() void {
    const Local = Pool.of(u8); // #error(S012): Pool has no function 'of'
    _ = Local;
    use(undefined);
    const p: Holder(Row) = undefined;
    const got = lend(&p, 3) catch |e| switch (e) {
        error.none_left => 0,
        error.too_many => 1,
    };
    const all = || => p.x.m;
    io.println($"{got} {all()}");
}
