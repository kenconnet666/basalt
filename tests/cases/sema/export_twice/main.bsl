// 两个都有人要的文件导出同一个名字：编译器说，不留给链接器
import .one;

export fn plugin() i32 { return 2; } // #error(S003): 'plugin' is exported by another file too

pub fn main() void {
    _ = one.plugin();
}
