// test { … } 里的声明只在测试构建里有：普通的代码用到是找不到的名字（syntax.md 第 18 节）
test {
    fn helper() u32 {
        return 7;
    }

    const fixture: u32 = 3;
}

pub fn main() void {
    _ = helper(); // #error(S001): unknown function 'helper'
    _ = fixture; // #error(S001): unknown name 'fixture'
}
