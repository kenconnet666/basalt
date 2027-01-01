// 普通函数的参数里写 ...（2027-01-01：以前把后面的整段都吞了，检查它的体时编译器自己倒掉）
fn log(level: i32, ...) void { _ = level; } // #error(P001): only an 'extern fn' (a C function) takes '...'

fn after(n: i32) bool { return n; } // #error(S002): expected bool, found i32

pub fn main() void {
    log(1);
    _ = after(2);
}
