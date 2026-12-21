// 编译期参数是一串调用（构建链：Entity(table("t_user").fields(.{ .id = Cols.i64_().primary() }))）：交给编译期的解释器算成常量
// （同 Zig 的 comptime 参数；2026-12-21，ORM 的实体改成构建链要它）；列的类型做在描述的类型参数里（ColT(T)），描述本身是普通的值
// 链上存的可选函数指针（.default(now)）在编译期的代码里判空、取出来当属性的值
// #output: 1 ada pk=1 default=1234
import std.io;

const Pk = struct {};
const Default = struct { by: *const fn () i64 };

fn now() i64 {
    return 1234;
}

fn ColT(T: type) type {
    return struct {
        pk: bool = false,
        len: u32 = 0,
        by: ?*const fn () i64 = null,
        pub const Value = T;
        pub fn default(self: ColT(T), f: *const fn () i64) ColT(T) {
            var c = self;
            c.by = f;
            return c;
        }
        pub fn primary(self: ColT(T)) ColT(T) {
            var c = self;
            c.pk = true;
            return c;
        }
        pub fn length(self: ColT(T), n: u32) ColT(T) {
            var c = self;
            c.len = n;
            return c;
        }
    };
}

const Cols = struct {
    pub fn i64_() ColT(i64) {
        return .{};
    }
    pub fn text() ColT([]const u8) {
        return .{};
    }
};

fn Spec(F: type) type {
    return struct { table: []const u8, fields: F };
}

const TableB = struct {
    name: []const u8,
    pub fn fields(self: TableB, fs: $F) Spec(F) {
        return .{ .table = self.name, .fields = fs };
    }
};

fn table(name: []const u8) TableB {
    return .{ .name = name };
}

fn ValueOf(C: type) type {
    return C.Value;
}

fn Entity(comptime spec: $S) type {
    comptime var fs: [#fields(#TypeOf(spec.fields)).len]#StructField = undefined;
    comptime {
        for f, i in #fields(#TypeOf(spec.fields)), [0..) {
            const c = #field(spec.fields, f.name);
            fs[i] = .{ .name = f.name, .type = ValueOf(f.type) };
            var at: u32 = 0;
            if (c.pk) at = #attr_set(.{Pk{}}, at);
            if (c.by) |d| at = #attr_set(.{Default{ .by = d }}, at);
            fs[i].attrs = at;
        }
    }
    return #Struct(&fs);
}

const User = Entity(table("t_user").fields(.{ .id = Cols.i64_().primary(), .name = Cols.text().length(50).default(now) }));

pub fn main() void {
    const u = User{ .id = 1, .name = "ada" };
    var n: usize = 0;
    var d: i64 = 0;
    for f in #fields(User) {
        if (#attr(f, Pk) != null) n += 1;
        if (#attr(f, Default)) |x| d += x.by();
    }
    io.println($"{u.id} {u.name} pk={n} default={d}");
}
