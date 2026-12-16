// 读写（std.md 第 3.3、5 节）：Reader / 带缓冲的读写 / 读写内存，fmt.buf_print / alloc_print / parse_int / parse_f64
// #test
// #no-snapshot
// #output: ok   buffered writer
// #output: ok   buffered reader lines
// #output: ok   read exact
// #output: ok   buf_print and alloc_print
// #output: ok   parse_int
// #output: ok   parse_f64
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
    w.print($"abc{12}") catch |err| return err;
    #expect(sink.written().len == 0) catch |err| return err; // 还在缓冲里
    w.print($"-{"0123456789"}-") catch |err| return err;
    bw.flush() catch |err| return err;
    #expect(sink.written() == "abc12-0123456789-") catch |err| return err;
}

test "buffered reader lines" {
    var src = io.BytesReader.init("one\r\ntwo\n\nlast");
    var buf: [4]u8 = undefined;
    var br = io.BufferedReader.init(src.reader(), &buf);
    var line: [16]u8 = undefined;
    #expect((br.read_line(&line) catch |err| return err).? == "one") catch |err| return err;
    #expect((br.read_line(&line) catch |err| return err).? == "two") catch |err| return err;
    #expect((br.read_line(&line) catch |err| return err).?.len == 0) catch |err| return err;
    #expect((br.read_line(&line) catch |err| return err).? == "last") catch |err| return err;
    #expect((br.read_line(&line) catch |err| return err) == null) catch |err| return err;
    var tiny: [2]u8 = undefined;
    var src2 = io.BytesReader.init("toolong\n");
    var br2 = io.BufferedReader.init(src2.reader(), &buf);
    #expect_error(error.no_space, br2.read_line(&tiny)) catch |err| return err;
}

test "read exact" {
    var src = io.BytesReader.init("hello");
    const r = src.reader();
    var four: [4]u8 = undefined;
    r.read_exact(&four) catch |err| return err;
    #expect((&four) == "hell") catch |err| return err;
    #expect_error(error.end_of_stream, r.read_exact(&four)) catch |err| return err;
}

test "buf_print and alloc_print" {
    var buf: [32]u8 = undefined;
    const s = fmt.buf_print(&buf, $"{3}+{4}={3 + 4}") catch |err| return err;
    #expect(s == "3+4=7") catch |err| return err;
    var tiny: [3]u8 = undefined;
    #expect_error(error.no_space, fmt.buf_print(&tiny, $"{12345}")) catch |err| return err;
    const a = testing.allocator();
    const name = fmt.alloc_print(a, $"frame_{7:03}.png") catch |err| return err;
    #expect(name == "frame_007.png") catch |err| { mem.free(a, name); return err; };
    mem.free(a, name);
}

test "parse_int" {
    #expect((fmt.parse_int(i32, "-123", 10) catch return error.invalid_number) == -123) catch |err| return err;
    #expect((fmt.parse_int(u8, "255", 10) catch return error.invalid_number) == 255) catch |err| return err;
    #expect((fmt.parse_int(i8, "-128", 10) catch return error.invalid_number) == -128) catch |err| return err;
    #expect((fmt.parse_int(u32, "ff", 16) catch return error.invalid_number) == 255) catch |err| return err;
    #expect((fmt.parse_int(u64, "1_000_000", 10) catch return error.invalid_number) == 1000000) catch |err| return err;
    #expect_error(error.overflow, fmt.parse_int(u8, "256", 10)) catch |err| return err;
    #expect_error(error.overflow, fmt.parse_int(i8, "128", 10)) catch |err| return err;
    #expect_error(error.invalid_number, fmt.parse_int(u32, "-5", 10)) catch |err| return err;
    #expect_error(error.invalid_number, fmt.parse_int(i32, "12a", 10)) catch |err| return err;
    #expect_error(error.invalid_number, fmt.parse_int(i32, "1__0", 10)) catch |err| return err;
    #expect_error(error.invalid_number, fmt.parse_int(i32, "", 10)) catch |err| return err;
    // base 0：按前缀
    #expect((fmt.parse_int(i32, "0x1F", 0) catch return error.invalid_number) == 31 and (fmt.parse_int(i32, "-0b101", 0) catch return error.invalid_number) == -5 and (fmt.parse_int(u16, "0o17", 0) catch return error.invalid_number) == 15) catch |err| return err;
    #expect((fmt.parse_int(i128, "1_000", 0) catch return error.invalid_number) == 1000 and (fmt.parse_int(u8, "0", 0) catch return error.invalid_number) == 0 and (fmt.parse_int(u8, "07", 0) catch return error.invalid_number) == 7) catch |err| return err;
    #expect_error(error.invalid_number, fmt.parse_int(i32, "0x", 0)) catch |err| return err;
    #expect_error(error.invalid_number, fmt.parse_int(i32, "0b2", 0)) catch |err| return err;
}

test "parse_f64" {
    #expect((fmt.parse_f64("3.25") catch return error.invalid_number) == 3.25) catch |err| return err;
    #expect((fmt.parse_f64("-1e3") catch return error.invalid_number) == -1000) catch |err| return err;
    #expect((fmt.parse_f32("0.1") catch return error.invalid_number) == 0.1) catch |err| return err;
    #expect((fmt.parse_f64("inf") catch return error.invalid_number) > 1e308) catch |err| return err;
    #expect_error(error.invalid_number, fmt.parse_f64(" 1")) catch |err| return err;
    #expect_error(error.invalid_number, fmt.parse_f64("0x10")) catch |err| return err;
    #expect_error(error.invalid_number, fmt.parse_f64("1e")) catch |err| return err;
}
