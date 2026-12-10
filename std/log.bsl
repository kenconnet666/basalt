//! 日志（std.md 第 5 节）：分级，写到标准错误（一行一条，"级别: 消息"）；低于 log.level 的连插值的洞都不算。
//!
//!     log.info($"载入 {path}");
//!
//! 还没做：编译期按级别 / 模块过滤、带字段的结构化日志、多线程按行输出（第六批的锁）、接 Tracy 的消息。

import std.io;
import std.fmt;

pub const Level = enum(u8) { debug, info, warn, err };

/// 低于它的不写
pub var level: Level = .info;

pub inline fn debug(s: fmt.Interp) void {
    if ((level as u8) > 0) return;
    const w = io.stderr();
    w.write("debug: ") catch {};
    #write(w, s) catch {};
    w.write("\n") catch {};
}

pub inline fn info(s: fmt.Interp) void {
    if ((level as u8) > 1) return;
    const w = io.stderr();
    w.write("info: ") catch {};
    #write(w, s) catch {};
    w.write("\n") catch {};
}

pub inline fn warn(s: fmt.Interp) void {
    if ((level as u8) > 2) return;
    const w = io.stderr();
    w.write("warn: ") catch {};
    #write(w, s) catch {};
    w.write("\n") catch {};
}

pub inline fn err(s: fmt.Interp) void {
    const w = io.stderr();
    w.write("error: ") catch {};
    #write(w, s) catch {};
    w.write("\n") catch {};
}
