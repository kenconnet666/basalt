// 走不到的那一支里：调一个报了 #compile_error 的函数，它又在编译期调别的有错的函数。
// 2027-01-02：试查倒回时，连带的错已经先删了几条，记着的位置过了头，编译器自己停住（界面库的 dom 包撞上）

const P = struct { a: i32 = 1 };

fn inner(T: type) u32 {
    const x: T = 1;
    _ = x;
    return 2;
}

fn middle(T: type) u32 {
    const q: T = 5;
    _ = q;
    return comptime inner(T);
}

fn outer(T: type) u32 {
    #compile_error("not this one");
    const w: T = 4;
    _ = w;
    return comptime middle(T);
}

fn mixed(T: type) u32 {
    const k: T = 6;
    #compile_error("not this one either");
    const z: T = 7;
    const n = comptime inner(T);
    _ = .{ k, z };
    return n;
}

// 走得到的那一处照样报
fn told(T: type) u32 {
    const y: T = 8; // #error(S002): expected
    _ = y;
    return 3;
}

pub fn main() void {
    if (comptime #size_of(P) == 1) { // 分开写：挤在一支里，后面报的错会把个数补回来，看不出过头
        _ = inner(P);
        const n = comptime outer(P);
        _ = n;
    }
    if (comptime #size_of(P) == 2) {
        _ = inner(P);
        const n = comptime mixed(P);
        _ = n;
    }
    if (comptime #size_of(P) == 3) {
        const n = comptime told(P);
        _ = n;
    }
    _ = told(P);
}
