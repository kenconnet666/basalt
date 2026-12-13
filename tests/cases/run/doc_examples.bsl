// 文档里的例子当测试（docs/build.md 第 3 节）：测试构建里 @example 的代码编成测试，名字是 "example: 属于谁"，
// 看得见这个文件的 import 和声明（不是 pub 的也看得见）
// #test
// #stage0: skip C++ 版的第 0 级不编文档里的例子
// #output: ok   普通的测试
// #output: ok   example: doc_examples
// #output: ok   example: twice
// #output: ok   example 2: twice
// #output: ok   example: Stack.push
// #output: 5 passed, 0 failed

//*
模块的说明里也可以有例子。
@example
    const s = fmt.alloc_print(mem.c_allocator(), $"{twice(21)}").!;
    defer mem.free(mem.c_allocator(), s);
    try #expect(s == "42");
*//

import std.core.mem;
import std.core.fmt;

// 乘 2。
// @param x 要乘的数
// @example
//     try #expect(twice(3) == 6);
// @example
//     // 例子里的注释照样是注释
//     const n = twice(-4);
//     try #expect(n == -8 and n == helper(-4));
pub fn twice(x: i32) i32 {
    return helper(x);
}

fn helper(x: i32) i32 {
    return x * 2;
}

pub const Stack = struct {
    items: [4]i32 = undefined,
    len: usize = 0,

    //*
    放一个进去。
    @example
        var s = Stack{};
        s.push(7);
        try #expect(s.len == 1 and s.items[0] == 7);
    *//
    pub fn push(self: *Stack, v: i32) void {
        self.items[self.len] = v;
        self.len += 1;
    }
};

test "普通的测试" {
    try #expect(twice(1) == 2);
}
