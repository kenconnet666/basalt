// 位标志的编译期检查（syntax.md 第 7.1 节）
// #batch: 3
@flags
const Mods = enum(u8) { shift, ctrl, alt };

@flags
const Valued = enum(u8) {
    a,
    b = 4, // #error(S002): a '@flags' member has no value
};

@flags
const Signed = enum(i8) { a, b }; // #error(S018): tag must be unsigned, found i8

@flags
const Many = enum(u8) { a, b, c, d, e, f, g, h, i }; // #error(S007): has 9 flags, more than the 8 bits of u8

fn use(v: Valued, s: Signed, k: Many) void {
    _ = v;
    _ = s;
    _ = k;
    const fixed: Mods = .{ .shift };
    fixed.alt = true; // #error(S009): can't assign to a constant
    var m: Mods = .{ .ctrl, 1 }; // #error(S002): a flags literal lists members
    m.ctrl += true; // #error(S002): a flag is a bool: set it with '='
    m += .ctrl; // #error(S002): '+=' doesn't apply to flags
    _ = &m.ctrl; // #error(S016): can't take the address of a flag
    _ = m.nope; // #error(S012): has no field 'nope'
    switch (m) { // #error(S002): can't switch on flags
        else => {},
    }
}
