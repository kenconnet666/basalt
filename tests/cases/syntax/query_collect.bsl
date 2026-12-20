// 查询的收集器写 collect；into 只继续查询（select x into y）。旧写法认得出来，报带改法的错
pub fn ok(xs: []const i32, a: mem.Allocator) void {
    const total = from x in xs where x > 0 select x collect list(a);
    const cont = from x in xs select x * 2 into y where y > 1 select y collect count;
}

pub fn old_list(xs: []const i32, a: mem.Allocator) void {
    const v = from x in xs select x into list(a); // #error(P001): 'into' continues the query ('select x into y'); collect with 'collect list(a)' / 'collect sum' …
}

pub fn old_sum(xs: []const i32) void {
    const v = from x in xs select x into sum; // #error(P001): 'into' continues the query ('select x into y'); collect with 'collect list(a)' / 'collect sum' …
}
