// 值上返回类型的方法（comptime self，syntax.md 第 16.2 节）：接收者要编译期就知道；得到的常量按类型名查，方法按方法名查

const Spec = struct {
    name: []const u8,

    fn fields(comptime self: Spec, T: type) type {
        _ = self;
        return struct { a: T };
    }

    fn Shape(comptime self: Spec, T: type) type { // #error(S107): method 'Shape' should be snake_case: 'shape'
        _ = self;
        return struct { b: T };
    }

    fn renamed(self: Spec, name: []const u8) Spec {
        _ = self;
        return .{ .name };
    }
};

fn table(name: []const u8) Spec {
    return .{ .name };
}

const Topic = table("t").fields(i32);
const pair = table("t").renamed("u").fields(i32); // #error(S107): type 'pair' should be PascalCase: 'Pair'
const named = comptime table("t").renamed("u");
const Other = table("t").Shape(i32);

fn use_all(t: Topic, p: pair, o: Other) i32 {
    return t.a + p.a + o.b + named.name.len as i32;
}

fn at_run_time(name: []const u8) void {
    const spec = table(name);
    _ = spec.fields(i32); // #error(S028): 'fields' takes 'comptime self', so this must be known when compiling
}

fn main() void {
    _ = use_all;
    at_run_time("x");
}
