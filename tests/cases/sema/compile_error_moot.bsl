// 泛型函数里 #compile_error 说了不收这个类型：它后面造的实例里连带的错不报；别处正经用着的照报
fn width(T: type) usize { return #fields(T).len; } // #error(S002): #fields takes a struct
fn deeper(T: type) usize { return width(T) + 1; }

fn Held(T: type) type {
    return struct {
        fn free(x: *T) void { for f in #fields(T) { _ = f; } _ = x; }
        fn drop(x: *T) void { _ = x.name; }
    };
}

fn keep(T: type) usize {
    if (comptime #type_kind(T) != .struct_)
        #compile_error("keep: give it a struct"); // #error(S029): keep: give it a struct
    var x: T = undefined;
    const free: *fn (*T) void = Held(T).free;
    free(&x);
    Held(T).drop(&x);
    return deeper(T);
}

pub fn main() void {
    _ = keep(u32);
    _ = keep(bool);
    _ = width(i64);
}
