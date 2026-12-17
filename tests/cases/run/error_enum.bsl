// 不同模块的错误枚举可以共用成员名。
// #output: ready missing timeout none ok
// #release
import std.io;
import std.core.{Failure};

const Status = enum { ready, stopped };
const FileError = enum(i16) { missing = -7, denied = 42 };
const NetworkError = enum { timeout, denied };
const Outcome = u32 | !FileError | !NetworkError | null;

fn legacy() !Status {
    return .ready;
}

fn open(mode: u32) Outcome {
    if (mode == 0) { return error.missing; }
    if (mode == 1) { return error.timeout; }
    if (mode == 2) { return null; }
    return 42;
}

fn explain(v: Outcome) []const u8 {
    return switch (v) {
        u32 => "ok",
        !FileError e => #error_name(e),
        !NetworkError e => #error_name(e),
        null => "none",
    };
}

fn qualified(remote: bool) Outcome {
    if (remote) {
        return NetworkError.denied;
    }
    return error.denied as !FileError;
}

fn kind(r: Outcome) u32 {
    if (r is !FileError) {
        return switch (r) {
            error.denied => 403,
            error.missing => 404,
        };
    }
    if (r is !NetworkError) {
        return 503;
    }
    return 200;
}

// 返回类型位置的 !T 是“可能出错的 T”，要返回标记的错误值用别名
const MarkedFile = !FileError;

fn mark(code: FileError) MarkedFile {
    return code;
}

fn unmark(code: !FileError) FileError {
    return code as FileError;
}

fn dual(bad: bool) FileError | !FileError {
    if (bad) {
        return error.denied;
    }
    return FileError.denied;
}

fn describe(code: !$E) []const u8 {
    return #error_name(code);
}

const Registration = enum { email_taken, unavailable };
const Details = struct { field: []const u8 };
const Problem = Failure(!Registration, Details);

fn register() u32 | Problem {
    return Problem{ .code = error.email_taken, .details = .{ .field = "email" } };
}

// 对外的标识独立于枚举顺序和源码中的成员拼写。未知标识保留在原消息中。
fn wire_id(e: !Registration) []const u8 {
    return switch (e) {
        error.email_taken => "account.email-taken",
        error.unavailable => "account.unavailable",
    };
}

const Message = struct { status: u16, id: []const u8, field: []const u8 };

fn to_message(problem: Problem) Message {
    const status: u16 = switch (problem.code) {
        error.email_taken => 409,
        error.unavailable => 503,
    };
    return .{ .status, .id = wire_id(problem.code), .field = problem.details.field };
}

fn parse_id(id: []const u8) !Registration | null {
    if (id == "account.email-taken") {
        return error.email_taken;
    }
    if (id == "account.unavailable") {
        return error.unavailable;
    }
    return null;
}

pub fn main() !void {
    if (kind(open(0)) != 404 or kind(qualified(false)) != 403 or kind(qualified(true)) != 503) {
        return error.mapping;
    }
    if (dual(true) is FileError) {
        return error.error_tag;
    }
    if (dual(false) is !FileError) {
        return error.value_tag;
    }
    const error_code: !FileError = error.missing;
    if (#size_of(!FileError) != #size_of(FileError) or describe(error_code) != "missing" or error_code as i16 != -7) {
        return error.identity;
    }
    if (unmark(mark(.denied)) != FileError.denied or #type_name(!FileError) != "!FileError") {
        return error.typed;
    }
    const result = register();
    if (result is Problem) {
        const message = to_message(result);
        if (message.status != 409 or message.id != "account.email-taken" or message.field != "email") {
            return error.protocol;
        }
        const parsed = parse_id(message.id);
        if (parsed == null) {
            return error.absent;
        }
        if (parsed != error.email_taken or result.details.field != "email" or result.name() != "email_taken") {
            return error.roundtrip;
        }
    } else {
        return error.no_problem;
    }
    if (parse_id("account.new-code") != null) {
        return error.unknown;
    }
    const v = try legacy();
    io.println($"{#tag_name(v)} {explain(open(0))} {explain(open(1))} {explain(open(2))} {explain(open(3))}");
}
