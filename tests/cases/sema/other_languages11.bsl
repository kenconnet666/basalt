// 别的语言的错误处理和可空：Ok / Err / Some、unwrap / unwrap_or / is_some / is_ok、if (可空的值)、x or 默认值、if let、反引号模板串、缺返回类型
// import 的别的写法、package / namespace：整条跳过，只说一句
import std.io;
import fs from "std"; // #error(P001): a module is named by its path, after 'import': 'import std.io;' (names from it: 'import std.io.{println};')
import { read } from "std/fs"; // #error(P001): a module is named by its path, after 'import'
import * as fs2 from "std/fs"; // #error(P001): a module is named by its path, after 'import'
use std::fs; // #error(P001): a module is brought in with 'import': 'import std.io;' (names from it: 'import std.io.{println};')
package main // #error(P001): there's no 'package' line here: a file is a module by where it sits (the file util.bsl in the folder app is 'import app.util;')

fn parse(s: []const u8) !i32 {
    if (s.len == 0) return Err("empty"); // #error(S001): unknown function 'Err': an error is returned by its name: 'return error.not_found;' (the return type is '!T')
    return Ok(1); // #error(S001): unknown function 'Ok': there's nothing to wrap it in: a value goes where a '?T' or '!T' is wanted as itself ('return x;')
}

fn find(n: i32) ?i32 {
    if (n > 0) return Some(n); // #error(S001): unknown function 'Some': there's nothing to wrap it in
    return null;
}

fn quiet() { // #error(P001): expected the return type ('void' if it returns nothing), found '{'
}

fn results() i32 {
    const a = parse("1").unwrap(); // #error(S002): this is !i32: taking the value out is written '.!' (it panics when there is none)
    const b = parse("1").unwrap_or(0); // #error(S002): this is !i32: a value to use instead of the error is written with 'catch': 'f() catch other'
    const c = find(1).unwrap_or(0); // #error(S002): this is ?i32: a value to use when it's null is written with '??': 'x ?? other'
    const d = find(1).expect("one"); // #error(S002): this is ?i32: taking the value out is written '.!' (it panics when there is none)
    const r = parse("1");
    if (r.is_ok()) {} // #error(S002): this is !i32: whether it failed is found by handling it: 'f() catch |e| { … }', or 'if (f()) |v| { … } else |e| { … }'
    if (find(1).is_some()) {} // #error(S002): this is ?i32: whether there is a value is a comparison with null: 'x != null'
    if (find(1).is_none()) {} // #error(S002): this is ?i32: whether it's empty is a comparison with null: 'x == null'
    const v = find(1);
    if (v) {} // #error(S002): expected bool, found ?i32 (an optional isn't a bool: compare it, 'x != null'; 'x ?? other' gives a value to use when it's null)
    if (parse("1")) {} // #error(S002): expected bool, found !i32 (it may be an error, not a bool: 'f() catch other' gives a value to use instead; 'if (f()) |v| { … } else |e| { … }' takes both ways)
    _ = r catch 0;
    const e = find(1) or 0; // #error(S002): expected bool, found ?i32: 'or' joins bools; a value to use when it's null is written 'x ?? other' (whether it has one is 'x != null')
    const f = parse("1") or 0; // #error(S002): expected bool, found !i32: 'or' joins bools; a value to use instead of the error is written 'f() catch other'
    if (!v) {} // #error(S002): expected bool, found ?i32 (an optional isn't a bool
    _ = .{ e, f };
    return a + b + c + d;
}

fn conditions() void {
    if let Some(v) = find(1) { // #error(P001): a condition can't declare a name: taking the value out of an optional is 'if (f()) |v| { … }' ('while (it.next()) |v| { … }')
        io.println($"{v}");
    }
}

fn conditions2() void {
    if (const v = find(1)) { // #error(P001): a condition can't declare a name
        io.println($"{v}");
    }
}

fn templates() void {
    const s = "b";
    const t = `x ${s} y`; // #error(L002): text with values in it is written with '$' and double quotes: '$"x = {x}"' (backticks only quote a name)
    io.println(t);
    io.println(s);
}

// 上面教的写法
fn parse2(s: []const u8) !i32 {
    if (s.len == 0) return error.empty;
    return 1;
}

fn find2(n: i32) ?i32 {
    if (n > 0) return n;
    return null;
}

fn taught() i32 {
    const a = parse2("1").!;
    const b = parse2("1") catch 0;
    const c = find2(1) ?? 0;
    const d = find2(1).!;
    var n: i32 = 0;
    if (parse2("1")) |v| { n += v; } else |e| { _ = e; }
    if (find2(1) != null) { n += 1; }
    if (find2(1) == null) { n += 1; }
    if (find2(1)) |v| { n += v; }
    const s = "b";
    io.println($"x {s} y");
    return a + b + c + d + n;
}

pub fn main() void {
    io.println($"{taught()}");
    _ = .{ parse, find, quiet, results, conditions, conditions2, templates };
}
