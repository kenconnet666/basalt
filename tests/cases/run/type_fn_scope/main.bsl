// #output: 4 3
import std.io;

pub const G(T: type) = struct {
    fn normalize(x: *T) i32 {
        x.* += 1;
        return 1;
    }
    fn bump(x: *T) i32 {
        x.* += 2;
        return 2;
    }
    pub fn f(a: T) T {
        var y = a;
        _ = normalize(&y) + bump(&y);
        return y;
    }
};

const Plain = struct {
    fn normalize(x: u32) u32 {
        return x + 2;
    }
    pub fn g(x: u32) u32 {
        return normalize(x);
    }
};

pub fn main() void {
    io.println($"{G(u32).f(1)} {Plain.g(1)}");
}
