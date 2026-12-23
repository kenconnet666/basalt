// 语法上坏掉的语句（成员、switch 的分支）里检查器不再报——那里多半是连带的；别的语句、成员、分支照常查
const P = struct {
    x: i32 = nope1, // #error(S001): unknown name 'nope1'
    y: i32 = nope2 +, // #error(P001): expected an expression, found ','
    z: i32 = nope3, // #error(S001): unknown name 'nope3'

    fn get(self: *const P) i32 {
        return self.zz; // #error(S012): P has no field 'zz'
    }
};

pub fn main() void {
    var n: i32 = 1;
    n = nope4; // #error(S001): unknown name 'nope4'
    n = nope5 +; // #error(P001): expected an expression, found ';'
    n = nope6; // #error(S001): unknown name 'nope6'
    switch (n) {
        1 => n = nope7, // #error(S001): unknown name 'nope7'
        2 => n = nope8 +, // #error(P001): expected an expression, found ','
        else => n = nope9, // #error(S001): unknown name 'nope9'
    }
}
