// 结构体里的函数不写类型名就能当值：和直接调一样，从里往外找；带 self 的排在模块里同名的后面；同名的常量当值时还是常量
// #output: 8 9 30
// #output: 7 12
import std.io;

fn call(f: *fn (i32) i32) i32 {
    return f(2);
}

fn shadow(x: i32) i32 {
    return x * 10;
}

const line: i32 = 7;

const S = struct {
    v: i32,

    fn twice(x: i32) i32 {
        return x * 2;
    }

    fn sum(self: S) i32 {
        return self.v + 1;
    }

    fn shadow(self: S) i32 {
        return self.v;
    }

    const Inner = struct {
        fn out() i32 {
            return call(twice) + 5;
        }
    };

    fn go(self: S) i32 {
        const f = sum;
        return call(twice) + f(self);
    }

    fn line(x: i32) i32 {
        return x + 5;
    }

    fn both() void {
        io.println($"{line} {line(line)}"); // 模块里的常量；调的是类型里的
    }

    fn outer() i32 {
        return call(shadow) + 10;
    }
};

pub fn main() void {
    const s = S{ .v = 3 };
    io.println($"{s.go()} {S.Inner.out()} {S.outer()}");
    S.both();
}
