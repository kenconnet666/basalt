// 泛型参数（$T）和模块里的名字重名：同普通参数一样报 S003（A 被盖住以后 A.xxx 的报错会指到不相干的地方）
const A = struct {
    pub fn go() i32 {
        return 1;
    }
};

fn first(xs: []const $A) A { // #error(S003): type parameter '$A' shadows a declaration of this module
    return xs[0];
}

fn uses() void {
    const xs = [_]i32{ 1, 2 };
    _ = first(xs[0..]);
    _ = A.go();
}
