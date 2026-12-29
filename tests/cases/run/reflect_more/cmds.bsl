// 命令：#decls(cmds) 列出这里 pub 的函数
pub const Cmd = struct { name: []const u8 };

// 打招呼
pub fn hello(who: []const u8) u32 {
    return who.len as u32;
}

// 加起来
pub fn add(a: u32, b: u32) u32 {
    return a + b;
}

@allow(.unused) fn hidden() void {} // 没写 pub：反射看不见
