// 普通的代码用了只给测试用的声明（S034）：basalt test 编得过、basalt build 就找不到，测试构建里也报
// #test
test fn sample() u32 {
    return 7;
}

test const limit: u32 = 3;

pub fn main() void {
    _ = sample(); // #error(S034): 'sample' is test-only (a 'test' declaration): only tests and other 'test' declarations can use it, a normal build doesn't have it
}

const default_limit = limit; // #error(S034): 'limit' is test-only (a 'test' declaration): only tests and other 'test' declarations can use it, a normal build doesn't have it

test "测试里能用" {
    try #expect(sample() + limit == 10);
}
