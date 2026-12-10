// 属性的编译期检查（syntax.md 第 4.1 节）：不认识的、用错地方的、参数不对的报 S025；用到 @deprecated 的警告 S105；位域不能取地址
// #batch: 3
@cold // #error(S025): doesn't apply to a global variable
const limit: u32 = 1;

@unknown // #error(S025): unknown attribute '@unknown'
fn f() void {}

@inline(.sometimes) // #error(S025): takes .always or .never
fn g() void {}

@align(3) // #error(S025): a power of two
var v: u32 = 0;

const S = struct {
    a: u64 @bits(65), // #error(S025): from 1 to 64
    b: f32 @bits(3), // #error(S025): needs an integer or bool field
    c: u8 @bits(9), // #error(S025): wider than u8
    k: u8 @bits(2),
};

@derive(.eq, .hash) // 第三批起认了（用例在 derive.bsl）
const P = struct { x: i32 };

@deprecated("use new_fn")
fn old_fn() void {}

const Old = struct {
    @deprecated
    legacy: u32 = 0,
};

fn user(s: *S, o: Old, p: P) void {
    old_fn(); // #error(S105): 'old_fn' is deprecated: use new_fn
    _ = o.legacy; // #error(S105): 'legacy' is deprecated
    _ = &s.k; // #error(S016): bit field
    _ = p;
    _ = limit;
    _ = v;
}

fn h(@cold x: u32) void { // #error(S025): not on parameters
    _ = x;
}
