// 照别的语言的习惯写的：C 的整数类型、C 字符串、List 里插一段
import std.io;
import std.core.mem;
import std.core.collections.{List};

extern "c" fn abs(x: c_int) i32; // #error(S001): c_int

pub fn main() void {
    var xs = List(u8).init(mem.c_allocator());
    defer xs.deinit();
    xs.insert_slice(0, "ab"); // #error(S012): did you mean 'replace_range'
    xs.remove_range(0, 1); // #error(S012): did you mean 'replace_range'
    io.println($"{mem.span("x")}"); // #error(S012): a C string becomes a slice with 'c.span(p)'
}
