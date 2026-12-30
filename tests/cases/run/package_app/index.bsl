// 包的根：auto import 对整个包的文件都生效（子文件夹也是）
auto import std.io;

pub import .text.more as extra; // 别的包写 import app.extra，包自己里面也能这样写

pub const version: u32 = 3;
