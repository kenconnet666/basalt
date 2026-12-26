// 数组长度调了函数（[count_pk(E)]#StructField）：交给编译期的解释器算，不用写 comptime（同 Zig，2026-12-21）；
// 造出来的结构体当泛型函数的参数类型，一层层传下去（以前类型函数报的错在推断参数时被退回去、实例留着出错的类型，生成时崩）
// #output: 3
import std.io;

const Pk = struct {};
const Ur = struct { @Pk user_id: i64, @Pk role_id: i64, x: i32 };

fn count_pk(E: type) usize {
    var n: usize = 0;
    for f in #fields(E) {
        if (#attr(f, Pk) != null) n += 1;
    }
    return n;
}

fn KeyOf(E: type) type {
    comptime var fs: [count_pk(E)]#StructField = undefined;
    comptime {
        var i: usize = 0;
        for f in #fields(E) {
            if (#attr(f, Pk) != null) {
                fs[i] = .{ .name = f.name, .type = f.type };
                i += 1;
            }
        }
    }
    return #Struct(&fs);
}

fn sum(E: type, key: KeyOf(E)) i64 {
    var s: i64 = 0;
    for f in #fields(KeyOf(E)) { s += #field(key, f.name); }
    return s;
}

fn outer(E: type, key: KeyOf(E)) i64 {
    return sum(E, key);
}

pub fn main() void {
    io.println($"{outer(Ur, .{ .user_id = 1, .role_id = 2 })}");
}
