// lambda 只给字面量、这次调用的结果也没说要什么：说写在哪、怎么写
fn once(f: Fn() $T) T { return f(); }

pub fn main() void {
    const a = once(|| => 3); // #error(S026): nothing says what this lambda gives 'once': all it gives is null, errors or literals
    const b = once(|| => { return 3; }); // #error(S026): write the type on one of them: '0 as u8'
    const c: []const u8 = once(|| => 3); // #error(S002): expected []const u8
    _ = a;
    _ = b;
    _ = c;
}
