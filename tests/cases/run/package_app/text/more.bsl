import ..util; // 往上一层的普通文件要写 import

pub fn twice(n: i32) i32 {
    return n * 2 + util.helper();
}

pub fn loud() u32 {
    return 7;
}

pub fn hello() void {
    io.println("hello from text"); // 包根 index.bsl 的 auto import 对子文件夹也生效
}
