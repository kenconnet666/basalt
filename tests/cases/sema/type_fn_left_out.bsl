// 类型函数里的 struct 用到跑完才知道的局部变量：说它是谁的、怎么改；#Int 的位数跑到才知道也行（2026-12-31，编译期从一段文字造包头时撞出来的）
const Piece = struct { name: []const u8, bits: u32 };

fn DataOf(comptime ps: []const Piece) type {
    var members: [ps.len]#StructField = undefined;
    for p, i in ps, [0..) { members[i] = .{ .name = p.name, .type = #Int(.unsigned, p.bits), .default = null }; }
    return #Struct(&members);
}

comptime fn total_of(ps: []const Piece) u32 {
    var n: u32 = 0;
    for p in ps { n += p.bits; }
    return n;
}

fn Good(comptime ps: []const Piece) type {
    const Data = DataOf(ps);
    const total = total_of(ps);
    return struct { pub const size = total / 8; data: Data };
}

fn Bad(comptime ps: []const Piece) type {
    var total: u32 = 0;
    for p in ps { total += p.bits; }
    return struct { pub const size = total / 8; }; // #error(S001): 'total' belongs to 'Bad' and is known only once that has run
}

const pieces = [_]Piece{ .{ .name = "a", .bits = 3 }, .{ .name = "b", .bits = 13 } };

pub fn main() void {
    const g = Good(&pieces){ .data = .{ .a = 7, .b = 8191 } };
    _ = g.data.b as u32 + Good(&pieces).size;
    _ = Bad(&pieces).size;
}
