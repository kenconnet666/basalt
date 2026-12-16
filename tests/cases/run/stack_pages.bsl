// #release
// #output: stack pages ok
// 栈的交接块、向上对齐、保护页是三次独立的加法。失败时保留调用方给的原始大小。
import std.core.co;
import std.io;

extern fn bs_stack_alloc(size: *usize) ?[*]u8;
extern fn bs_stack_free(lo: [*]u8, size: usize) void;

fn noop() void {}

pub fn main() anyerror!void {
    const max = ~(0 as usize);
    for ([_]usize{ 0, max, max - 4095, max >> 1 }) |request| {
        var n = request;
        if (bs_stack_alloc(&n)) |p| {
            bs_stack_free(p, n);
            return error.bad_size;
        }
        #expect(n == request) catch |err| return err;
    }
    if (co.spawn(.{ .stack_size = max }, noop, .{})) |value| {
        var unexpected = value;
        unexpected.deinit();
        return error.wrapped_size;
    } else |e| (#expect(e == error.out_of_memory) catch |err| return err);

    var page: usize = 1;
    const first = bs_stack_alloc(&page) orelse return error.no_page;
    #expect(page > 1 and #int_from_ptr(first) % page == 0) catch |err| { bs_stack_free(first, page); return err; };
    var size = page + 1;
    const p = bs_stack_alloc(&size) orelse { bs_stack_free(first, page); return error.no_stack; };
    const failed_with: ?anyerror = finish: {
        #expect(size == 2 * page and #int_from_ptr(p) % page == 0) catch |err| break :finish err;
        p[0] = 17;
        p[size - 1] = 29;
        #expect(p[0] == 17 and p[size - 1] == 29) catch |err| break :finish err;
        io.println("stack pages ok");
        break :finish null;
    };
    bs_stack_free(p, size);
    bs_stack_free(first, page);
    if (failed_with) |failure| return failure;
}
