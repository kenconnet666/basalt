// .名字、.{ … } 落在 A | B 上：几个成员都认得时要写明，一个都不认得的照旧报
const A = enum { on, off };
const B = union(enum) { on, n: i32 };
const C = struct { n: i32 };

fn use(x: A | B | C) void { _ = x; }

pub fn main() void {
    use(.off);
    use(.on); // #error(S006): both A and B take this literal: write '.on as A'
    use(.on as B);
    use(.{ .n = 1 }); // #error(S006): both B and C take this literal
    use(C{ .n = 1 });
    use(.up); // #error(S012): has no variant 'up'
}
