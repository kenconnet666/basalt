// #output: green true true 42 1.5 green 0
// &.名字、&null、&1 交给 *const T：指着一份只读的常量（2026-12-31；&.{ … } 一直能写）
import std.io;

const Kind = enum { red, green };
const V = union(enum) { a: i32, none };

fn name(p: *const Kind) []const u8 { return #tag_name(p.*); }
fn empty(p: *const V) bool { return p.* is .none; }
fn nothing(p: *const ?i32) bool { return p.* == null; }
fn next(p: *const i64) i64 { return p.* + 1; }
fn maybe(p: ?*const f32) f32 { return if (p) |x| x.* else 0; }

const fixed: *const Kind = &.green;

pub fn main() void {
    io.println($"{name(&.green)} {empty(&.none)} {nothing(&null)} {next(&41)} {maybe(&1.5)} {name(fixed)} {maybe(null)}");
}
