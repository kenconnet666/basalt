// @like(T)：T 里没有的字段、类型对不上的在调用处报；只能写在 $T 的参数上
const User = struct { name: []const u8, age: ?u8 };

fn set(@like(User) sets: $S) void { _ = sets; }

fn bad(@like(User) n: i32) void { _ = n; } // #error(S025): '@like(T)' goes on a '$T' parameter
fn other(@align(8) n: i32) void { _ = n; } // #error(S025): the attributes for a parameter are '@like(T)', '@arena', '@keeps' and '@checked(f)'

pub fn main() void {
    set(.{ .age = 3 });
    set(.{ .agee = 3 }); // #error(S012): User has no field 'agee'
    set(.{ .age = "x" }); // #error(S002): expected u8, found []const u8
    set(.{"x"}); // #error(S002): name the fields here
    bad(1);
    other(1);
}
