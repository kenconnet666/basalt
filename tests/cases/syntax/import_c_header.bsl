// C 的头文件不是照文件名 import 的：说怎么起名、只要一两个函数时怎么写
import "string.h"; // #error(P001): a C header is named in package.jsonc
import c "stdio.h"; // #error(P001): a C header is named in package.jsonc
import std.io;

pub fn main() void { io.println("ok"); }
