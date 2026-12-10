pub import .more.*; // 转出 more.bsl 导出的全部（import .text.* 的也看得见 twice、loud）

pub fn shout(n: u32) u32 {
    return n * 100 + loud(); // loud：同文件夹 more.bsl 的 pub fn
}
