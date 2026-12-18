// 读写（std.md 第 3.3、5 节）：Reader / 带缓冲的读写 / 读写内存，fmt.buf_print / alloc_print / parse_int / parse_float
// #test
// #no-snapshot
// #output: ok   buffered writer
// #output: ok   buffered reader lines
// #output: ok   read exact
// #output: ok   buf_print and alloc_print
// #output: ok   parse_int
// #output: ok   parse_float
// #output: 6 passed
import std.io;
import std.core.fmt;
import std.core.mem;
import std.core.testing;

test "buffered writer" {
    var out_buf: [64]u8 = undefined;
    var sink = io.FixedWriter.init(&out_buf);
    var small: [8]u8 = undefined;
    var bw = io.BufferedWriter.init(sink.writer(), &small);
    const w = bw.writer();
    try w.print($"abc{12}");
    try #expect(sink.written().len == 0); // 还在缓冲里
    try w.print($"-{"0123456789"}-");
    try bw.flush();
    try #expect(sink.written() == "abc12-0123456789-");
}

test "buffered reader lines" {
    var src = io.BytesReader.init("one\r\ntwo\n\nlast");
    var buf: [4]u8 = undefined;
    var br = io.BufferedReader.init(src.reader(), &buf);
    var line: [16]u8 = undefined;
    try #expect((try br.read_line(&line)).! == "one");
    try #expect((try br.read_line(&line)).! == "two");
    try #expect((try br.read_line(&line)).!.len == 0);
    try #expect((try br.read_line(&line)).! == "last");
    try #expect((try br.read_line(&line)) == null);
    var tiny: [2]u8 = undefined;
    var src2 = io.BytesReader.init("toolong\n");
    var br2 = io.BufferedReader.init(src2.reader(), &buf);
    try #expect_error(error.no_space, br2.read_line(&tiny));
}

test "read exact" {
    var src = io.BytesReader.init("hello");
    const r = src.reader();
    var four: [4]u8 = undefined;
    try r.read_exact(&four);
    try #expect((&four) == "hell");
    try #expect_error(error.end_of_stream, r.read_exact(&four));
}

test "buf_print and alloc_print" {
    var buf: [32]u8 = undefined;
    const s = try fmt.buf_print(&buf, $"{3}+{4}={3 + 4}");
    try #expect(s == "3+4=7");
    var tiny: [3]u8 = undefined;
    try #expect_error(error.no_space, fmt.buf_print(&tiny, $"{12345}"));
    const a = testing.allocator();
    const name = fmt.alloc_print(a, $"frame_{7:03}.png");
    defer mem.free(a, name);
    try #expect(name == "frame_007.png");
}

test "parse_int" {
    try #expect((fmt.parse_int(i32, "-123", 10) catch return error.invalid_number) == -123);
    try #expect((fmt.parse_int(u8, "255", 10) catch return error.invalid_number) == 255);
    try #expect((fmt.parse_int(i8, "-128", 10) catch return error.invalid_number) == -128);
    try #expect((fmt.parse_int(u32, "ff", 16) catch return error.invalid_number) == 255);
    try #expect((fmt.parse_int(u64, "1_000_000", 10) catch return error.invalid_number) == 1000000);
    try #expect_error(error.overflow, fmt.parse_int(u8, "256", 10));
    try #expect_error(error.overflow, fmt.parse_int(i8, "128", 10));
    try #expect_error(error.invalid_number, fmt.parse_int(u32, "-5", 10));
    try #expect_error(error.invalid_number, fmt.parse_int(i32, "12a", 10));
    try #expect_error(error.invalid_number, fmt.parse_int(i32, "1__0", 10));
    try #expect_error(error.invalid_number, fmt.parse_int(i32, "", 10));
    // base 0：按前缀
    try #expect((fmt.parse_int(i32, "0x1F", 0) catch return error.invalid_number) == 31 and (fmt.parse_int(i32, "-0b101", 0) catch return error.invalid_number) == -5 and (fmt.parse_int(u16, "0o17", 0) catch return error.invalid_number) == 15);
    try #expect((fmt.parse_int(i128, "1_000", 0) catch return error.invalid_number) == 1000 and (fmt.parse_int(u8, "0", 0) catch return error.invalid_number) == 0 and (fmt.parse_int(u8, "07", 0) catch return error.invalid_number) == 7);
    try #expect_error(error.invalid_number, fmt.parse_int(i32, "0x", 0));
    try #expect_error(error.invalid_number, fmt.parse_int(i32, "0b2", 0));
}

test "parse_float" {
    try #expect((fmt.parse_float(f64, "3.25") catch return error.invalid_number) == 3.25);
    try #expect((fmt.parse_float(f64, "-1e3") catch return error.invalid_number) == -1000);
    try #expect((fmt.parse_float(f32, "0.1") catch return error.invalid_number) == 0.1);
    try #expect((fmt.parse_float(f64, "inf") catch return error.invalid_number) > 1e308);
    try #expect_error(error.invalid_number, fmt.parse_float(f64, " 1"));
    try #expect_error(error.invalid_number, fmt.parse_float(f64, "0x10"));
    try #expect_error(error.invalid_number, fmt.parse_float(f64, "1e"));
}
