// 类型函数造结构体时带上库定义的属性（2026-12-21 自己定的：ORM 的实体改成构建链以后，链在编译期变成这些属性，
// 读属性的代码不用改）：#attr_set(.{ 值, … }) 造一组属性给编号，#StructField 的 .attrs 收它，#Struct 的第二个参数是类型上的
// #output: t_user id:pk id:col=uid name:col=user_name
import std.io;

const Pk = struct {};
const Col = struct { name: []const u8 };
const Table = struct { name: []const u8 };

const Spec = struct { name: []const u8, ty: type, pk: bool = false, col: []const u8 = "" };

fn Entity(comptime table: []const u8, comptime specs: []const Spec) type {
    comptime var fs: [specs.len]#StructField = undefined;
    comptime {
        for sp, i in specs, [0..) {
            fs[i] = .{ .name = sp.name, .type = sp.ty };
            if (sp.pk) fs[i].attrs = #attr_set(.{Pk{}});
            if (sp.col.len != 0) fs[i].attrs = #attr_set(.{Col{ .name = sp.col }}, fs[i].attrs); // 接在已有的后面
        }
    }
    return #Struct(&fs, #attr_set(.{Table{ .name = table }}));
}

const User = Entity("t_user", &.{ .{ .name = "id", .ty = i64, .pk = true, .col = "uid" }, .{ .name = "name", .ty = []const u8, .col = "user_name" } });

pub fn main() void {
    io.print(#attr(User, Table).!.name);
    for f in #fields(User) {
        if (#attr(f, Pk) != null) io.print($" {f.name}:pk");
        if (#attr(f, Col)) |c| io.print($" {f.name}:col={c.name}");
    }
    io.println("");
    const u = User{ .id = 1, .name = "ada" };
    _ = u;
}
