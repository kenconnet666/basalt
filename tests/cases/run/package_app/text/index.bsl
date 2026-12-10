pub fn shout(n: u32) u32 {
    return n * 100 + loud(); // loud：同文件夹 more.bsl 的 pub fn
}
