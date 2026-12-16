// 不同模块的错误枚举可以共用成员名。
// #output: ready missing timeout none ok
// #release
import std.io;
import std.core.{Failure};

const Status = enum { ready, stopped };
const FileError = enum(i16) { missing = -7, denied = 42 };
const NetworkError = enum { timeout, denied };
const Outcome = u32 | FileError | NetworkError | null;

fn legacy() anyerror!Status {
    return .ready;
}

fn open(mode: u32) Outcome {
    if mode == 0 { return FileError.missing; }
    if mode == 1 { return NetworkError.timeout; }
    if mode == 2 { return null; }
    return 42;
}

fn explain(v: Outcome) []const u8 {
    return switch v {
        u32 => "ok",
        FileError e => #tag_name(e),
        NetworkError e => #tag_name(e),
        null => "none",
    };
}

fn qualified(remote: bool) Outcome {
    if remote {
        return NetworkError.denied;
    }
    return FileError.denied;
}

fn kind(r: Outcome) u32 {
    if r is FileError {
        return switch r {
            .denied => 403,
            .missing => 404,
        };
    }
    if r is NetworkError {
        return 503;
    }
    return 200;
}

// 错误就是枚举值，经过普通函数和泛型后类型不变。
fn describe(code: $E) []const u8 {
    return #tag_name(code);
}

const Registration = enum { email_taken, unavailable };
const Details = struct { field: []const u8 };
const Problem = Failure(Registration, Details);

fn register() u32 | Problem {
    return Problem{ .code = Registration.email_taken, .details = .{ .field = "email" } };
}

// 对外的标识独立于枚举顺序和源码中的成员拼写。未知标识保留在原消息中。
fn wire_id(e: Registration) []const u8 {
    return switch e {
        .email_taken => "account.email-taken",
        .unavailable => "account.unavailable",
    };
}

const Message = struct { status: u16, id: []const u8, field: []const u8 };

fn to_message(problem: Problem) Message {
    const status: u16 = switch problem.code {
        .email_taken => 409,
        .unavailable => 503,
    };
    return .{ .status, .id = wire_id(problem.code), .field = problem.details.field };
}

fn parse_id(id: []const u8) Registration | null {
    if id == "account.email-taken" {
        return Registration.email_taken;
    }
    if id == "account.unavailable" {
        return Registration.unavailable;
    }
    return null;
}

pub fn main() anyerror!void {
    if kind(open(0)) != 404 or kind(qualified(false)) != 403 or kind(qualified(true)) != 503 {
        return error.mapping;
    }
    const code = FileError.missing;
    if describe(code) != "missing" or code as i16 != -7 or #type_name(#TypeOf(code)) != "FileError" {
        return error.identity;
    }
    const result = register();
    if result is Problem {
        const message = to_message(result);
        if message.status != 409 or message.id != "account.email-taken" or message.field != "email" {
            return error.protocol;
        }
        const parsed = parse_id(message.id);
        if parsed == null {
            return error.absent;
        }
        if parsed != Registration.email_taken or result.details.field != "email" or result.name() != "email_taken" {
            return error.roundtrip;
        }
    } else {
        return error.no_problem;
    }
    if parse_id("account.new-code") != null {
        return error.unknown;
    }
    const v = legacy() catch |err| return err;
    io.println($"{#tag_name(v)} {explain(open(0))} {explain(open(1))} {explain(open(2))} {explain(open(3))}");
}
