//*
libclang 的 C 接口（读 C 头文件用，cimport.bsl）：只绑用到的几十个，运行时按名字从库里取（同 llvm/llvm.bsl 载 libLLVM）。
布局、值照 clang-c/Index.h（LLVM 23.1.7）；libclang 的 C 接口是稳定的 ABI，升级 LLVM 时对一遍这里用到的。
库在哪：Windows 是工具链（tools/toolchain/toolchain.ps1 装的自己的包）的 bin/libclang.dll，Linux / macOS 是 tools/toolchain/toolchain.sh 装的包的 lib/libclang.so / .dylib。
C 的枚举翻成整数和常量（libclang 会给出这里没列的值）。
*//

import builtin;
import basalt.platform.toolchain;
import std.core.c;
import std.sys;
import std.core.mem;
import std.core.fmt;
import std.core.collections.{RawList};

pub const version = "23.1.7"; // 和工具链里的 LLVM 一样（tools/toolchain/toolchain.ps1）

pub const TranslationUnit = struct {};

pub const Cursor = struct {
    kind: i32,
    xdata: i32,
    data: [3]?*const anyopaque,
};

pub const Type = struct {
    kind: i32,
    data: [2]?*anyopaque,
};

pub const String = struct {
    data: ?*const anyopaque,
    private_flags: u32,
};

pub const SourceLocation = struct {
    ptr_data: [2]?*const anyopaque,
    int_data: u32,
};

// 没存盘的文件（clang 当它在磁盘上）
pub const UnsavedFile = struct {
    filename: [*:0]const u8,
    contents: [*]const u8,
    length: c.c_ulong,
};

// enum CXCursorKind（用到的）
pub const CursorKind = struct {
    pub const struct_decl: i32 = 2;
    pub const union_decl: i32 = 3;
    pub const enum_decl: i32 = 5;
    pub const field_decl: i32 = 6;
    pub const enum_constant_decl: i32 = 7;
    pub const function_decl: i32 = 8;
    pub const var_decl: i32 = 9;
    pub const parm_decl: i32 = 10;
    pub const typedef_decl: i32 = 20;
    pub const linkage_spec: i32 = 23;
    pub const member_ref_expr: i32 = 102;
    pub const call_expr: i32 = 103;
    pub const paren_expr: i32 = 111;
    pub const unexposed_expr: i32 = 100; // 隐式转换这些没有自己种类的
    pub const cstyle_cast_expr: i32 = 117;
    pub const string_literal: i32 = 109;
    pub const macro_definition: i32 = 501;
};

// enum CXTypeKind（用到的）
pub const TypeKind = struct {
    pub const invalid: i32 = 0;
    pub const unexposed: i32 = 1;
    pub const void_: i32 = 2;
    pub const bool_: i32 = 3;
    pub const char_u: i32 = 4;
    pub const uchar: i32 = 5;
    pub const ushort: i32 = 8;
    pub const uint: i32 = 9;
    pub const ulong: i32 = 10;
    pub const ulonglong: i32 = 11;
    pub const uint128: i32 = 12;
    pub const char_s: i32 = 13;
    pub const schar: i32 = 14;
    pub const wchar: i32 = 15;
    pub const short: i32 = 16;
    pub const int: i32 = 17;
    pub const long: i32 = 18;
    pub const longlong: i32 = 19;
    pub const int128: i32 = 20;
    pub const float: i32 = 21;
    pub const double: i32 = 22;
    pub const long_double: i32 = 23;
    pub const float128: i32 = 30;
    pub const float16: i32 = 32;
    pub const bfloat16: i32 = 39;
    pub const char16: i32 = 6;
    pub const char32: i32 = 7;
    pub const pointer: i32 = 101;
    pub const record: i32 = 105;
    pub const enum_: i32 = 106;
    pub const typedef: i32 = 107;
    pub const function_no_proto: i32 = 110;
    pub const function_proto: i32 = 111;
    pub const constant_array: i32 = 112;
    pub const incomplete_array: i32 = 114;
    pub const elaborated: i32 = 119;
    pub const attributed: i32 = 163;
    pub const btf_tag_attributed: i32 = 178;
};

pub const child_break: i32 = 0; // enum CXChildVisitResult
pub const child_continue: i32 = 1;
pub const child_recurse: i32 = 2;
pub const field_continue: i32 = 1; // enum CXVisitorResult
pub const sc_static: i32 = 3; // enum CX_StorageClass
pub const tls_none: i32 = 0; // enum CXTLSKind
pub const eval_int: i32 = 1; // CXEvalResultKind
pub const eval_float: i32 = 2;
pub const eval_str_literal: i32 = 4;
pub const tu_detailed_preprocessing_record: u32 = 0x01; // enum CXTranslationUnit_Flags
pub const tu_skip_function_bodies: u32 = 0x40;
pub const tu_keep_going: u32 = 0x200;

pub const CursorVisitor = *fn (Cursor, Cursor, ?*anyopaque) i32;
pub const FieldVisitor = *fn (Cursor, ?*anyopaque) i32;

pub const Api = struct {
    create_index: *fn (i32, i32) ?*anyopaque,
    dispose_index: *fn (?*anyopaque) void,
    parse_translation_unit2_full_argv: *fn (
        ?*anyopaque, ?[*:0]const u8, [*]const [*:0]const u8, i32, ?[*]UnsavedFile, u32, u32, *?*TranslationUnit
    ) i32,
    dispose_translation_unit: *fn (?*TranslationUnit) void,
    get_num_diagnostics: *fn (?*TranslationUnit) u32,
    get_diagnostic: *fn (?*TranslationUnit, u32) ?*anyopaque,
    get_diagnostic_severity: *fn (?*anyopaque) i32,
    format_diagnostic: *fn (?*anyopaque, u32) String,
    dispose_diagnostic: *fn (?*anyopaque) void,
    get_diagnostic_location: *fn (?*anyopaque) SourceLocation,
    get_translation_unit_cursor: *fn (?*TranslationUnit) Cursor,
    visit_children: *fn (Cursor, CursorVisitor, ?*anyopaque) u32,
    get_cursor_spelling: *fn (Cursor) String,
    get_cursor_usr: *fn (Cursor) String,
    get_c_string: *fn (String) ?[*:0]const u8,
    dispose_string: *fn (String) void,
    get_cursor_location: *fn (Cursor) SourceLocation,
    get_expansion_location: *fn (SourceLocation, ?*?*anyopaque, ?*u32, ?*u32, ?*u32) void,
    get_file_name: *fn (?*anyopaque) String,
    get_cursor_type: *fn (Cursor) Type,
    get_canonical_type: *fn (Type) Type,
    get_pointee_type: *fn (Type) Type,
    is_const_qualified_type: *fn (Type) u32,
    is_volatile_qualified_type: *fn (Type) u32,
    get_array_size: *fn (Type) i64,
    get_array_element_type: *fn (Type) Type,
    type_get_size_of: *fn (Type) i64,
    type_get_align_of: *fn (Type) i64,
    cursor_get_offset_of_field: *fn (Cursor) i64,
    cursor_is_bit_field: *fn (Cursor) u32,
    get_type_declaration: *fn (Type) Cursor,
    get_typedef_decl_underlying_type: *fn (Cursor) Type,
    get_enum_decl_integer_type: *fn (Cursor) Type,
    get_enum_constant_decl_value: *fn (Cursor) i64,
    get_enum_constant_decl_unsigned_value: *fn (Cursor) u64,
    get_canonical_cursor: *fn (Cursor) Cursor,
    get_cursor_definition: *fn (Cursor) Cursor,
    cursor_is_null: *fn (Cursor) i32,
    cursor_is_anonymous: *fn (Cursor) u32,
    type_get_named_type: *fn (Type) Type,
    type_get_modified_type: *fn (Type) Type,
    get_result_type: *fn (Type) Type,
    get_num_arg_types: *fn (Type) i32,
    get_arg_type: *fn (Type, u32) Type,
    is_function_type_variadic: *fn (Type) u32,
    cursor_get_num_arguments: *fn (Cursor) i32,
    cursor_get_argument: *fn (Cursor, u32) Cursor,
    cursor_get_storage_class: *fn (Cursor) i32,
    cursor_is_function_inlined: *fn (Cursor) u32,
    get_cursor_tls_kind: *fn (Cursor) i32,
    cursor_evaluate: *fn (Cursor) ?*anyopaque,
    eval_result_get_kind: *fn (?*anyopaque) i32,
    eval_result_get_as_long_long: *fn (?*anyopaque) i64,
    eval_result_is_unsigned_int: *fn (?*anyopaque) u32,
    eval_result_get_as_unsigned: *fn (?*anyopaque) u64,
    eval_result_get_as_double: *fn (?*anyopaque) f64,
    eval_result_get_as_str: *fn (?*anyopaque) ?[*:0]const u8,
    eval_result_dispose: *fn (?*anyopaque) void,
    cursor_is_macro_function_like: *fn (Cursor) u32,
    cursor_is_macro_builtin: *fn (Cursor) u32,
    get_type_spelling: *fn (Type) String,
    type_visit_fields: *fn (Type, FieldVisitor, ?*anyopaque) u32,
    is_invalid_declaration: *fn (Cursor) u32,
    get_unqualified_type: *fn (Type) Type,
    hash_cursor: *fn (Cursor) u32,
    equal_cursors: *fn (Cursor, Cursor) u32,
    get_inclusions: *fn (
        ?*TranslationUnit, *fn (?*anyopaque, ?*SourceLocation, u32, ?*anyopaque) void, ?*anyopaque
    ) void,

    pub fn load(lib: *const sys.Library) !Api {
        return .{
            .create_index = try lib.require(*fn (i32, i32) ?*anyopaque, "clang_createIndex"),
            .dispose_index = try lib.require(*fn (?*anyopaque) void, "clang_disposeIndex"),
            .parse_translation_unit2_full_argv = try lib.require(
                *fn (
                    ?*anyopaque, ?[*:0]const u8, [*]const [*:0]const u8, i32, ?[*]UnsavedFile, u32, u32,
                    *?*TranslationUnit
                ) i32,
                "clang_parseTranslationUnit2FullArgv"
            ),
            .dispose_translation_unit = try lib.require(*fn (?*TranslationUnit) void, "clang_disposeTranslationUnit"),
            .get_num_diagnostics = try lib.require(*fn (?*TranslationUnit) u32, "clang_getNumDiagnostics"),
            .get_diagnostic = try lib.require(*fn (?*TranslationUnit, u32) ?*anyopaque, "clang_getDiagnostic"),
            .get_diagnostic_severity = try lib.require(*fn (?*anyopaque) i32, "clang_getDiagnosticSeverity"),
            .format_diagnostic = try lib.require(*fn (?*anyopaque, u32) String, "clang_formatDiagnostic"),
            .dispose_diagnostic = try lib.require(*fn (?*anyopaque) void, "clang_disposeDiagnostic"),
            .get_diagnostic_location = try lib.require(
                *fn (?*anyopaque) SourceLocation, "clang_getDiagnosticLocation"
            ),
            .get_translation_unit_cursor = try lib.require(
                *fn (?*TranslationUnit) Cursor, "clang_getTranslationUnitCursor"
            ),
            .visit_children = try lib.require(*fn (Cursor, CursorVisitor, ?*anyopaque) u32, "clang_visitChildren"),
            .get_cursor_spelling = try lib.require(*fn (Cursor) String, "clang_getCursorSpelling"),
            .get_cursor_usr = try lib.require(*fn (Cursor) String, "clang_getCursorUSR"),
            .get_c_string = try lib.require(*fn (String) ?[*:0]const u8, "clang_getCString"),
            .dispose_string = try lib.require(*fn (String) void, "clang_disposeString"),
            .get_cursor_location = try lib.require(*fn (Cursor) SourceLocation, "clang_getCursorLocation"),
            .get_expansion_location = try lib.require(
                *fn (SourceLocation, ?*?*anyopaque, ?*u32, ?*u32, ?*u32) void, "clang_getExpansionLocation"
            ),
            .get_file_name = try lib.require(*fn (?*anyopaque) String, "clang_getFileName"),
            .get_cursor_type = try lib.require(*fn (Cursor) Type, "clang_getCursorType"),
            .get_canonical_type = try lib.require(*fn (Type) Type, "clang_getCanonicalType"),
            .get_pointee_type = try lib.require(*fn (Type) Type, "clang_getPointeeType"),
            .is_const_qualified_type = try lib.require(*fn (Type) u32, "clang_isConstQualifiedType"),
            .is_volatile_qualified_type = try lib.require(*fn (Type) u32, "clang_isVolatileQualifiedType"),
            .get_array_size = try lib.require(*fn (Type) i64, "clang_getArraySize"),
            .get_array_element_type = try lib.require(*fn (Type) Type, "clang_getArrayElementType"),
            .type_get_size_of = try lib.require(*fn (Type) i64, "clang_Type_getSizeOf"),
            .type_get_align_of = try lib.require(*fn (Type) i64, "clang_Type_getAlignOf"),
            .cursor_get_offset_of_field = try lib.require(*fn (Cursor) i64, "clang_Cursor_getOffsetOfField"),
            .cursor_is_bit_field = try lib.require(*fn (Cursor) u32, "clang_Cursor_isBitField"),
            .get_type_declaration = try lib.require(*fn (Type) Cursor, "clang_getTypeDeclaration"),
            .get_typedef_decl_underlying_type = try lib.require(
                *fn (Cursor) Type, "clang_getTypedefDeclUnderlyingType"
            ),
            .get_enum_decl_integer_type = try lib.require(*fn (Cursor) Type, "clang_getEnumDeclIntegerType"),
            .get_enum_constant_decl_value = try lib.require(*fn (Cursor) i64, "clang_getEnumConstantDeclValue"),
            .get_enum_constant_decl_unsigned_value = try lib.require(
                *fn (Cursor) u64, "clang_getEnumConstantDeclUnsignedValue"
            ),
            .get_canonical_cursor = try lib.require(*fn (Cursor) Cursor, "clang_getCanonicalCursor"),
            .get_cursor_definition = try lib.require(*fn (Cursor) Cursor, "clang_getCursorDefinition"),
            .cursor_is_null = try lib.require(*fn (Cursor) i32, "clang_Cursor_isNull"),
            .cursor_is_anonymous = try lib.require(*fn (Cursor) u32, "clang_Cursor_isAnonymous"),
            .type_get_named_type = try lib.require(*fn (Type) Type, "clang_Type_getNamedType"),
            .type_get_modified_type = try lib.require(*fn (Type) Type, "clang_Type_getModifiedType"),
            .get_result_type = try lib.require(*fn (Type) Type, "clang_getResultType"),
            .get_num_arg_types = try lib.require(*fn (Type) i32, "clang_getNumArgTypes"),
            .get_arg_type = try lib.require(*fn (Type, u32) Type, "clang_getArgType"),
            .is_function_type_variadic = try lib.require(*fn (Type) u32, "clang_isFunctionTypeVariadic"),
            .cursor_get_num_arguments = try lib.require(*fn (Cursor) i32, "clang_Cursor_getNumArguments"),
            .cursor_get_argument = try lib.require(*fn (Cursor, u32) Cursor, "clang_Cursor_getArgument"),
            .cursor_get_storage_class = try lib.require(*fn (Cursor) i32, "clang_Cursor_getStorageClass"),
            .cursor_is_function_inlined = try lib.require(*fn (Cursor) u32, "clang_Cursor_isFunctionInlined"),
            .get_cursor_tls_kind = try lib.require(*fn (Cursor) i32, "clang_getCursorTLSKind"),
            .cursor_evaluate = try lib.require(*fn (Cursor) ?*anyopaque, "clang_Cursor_Evaluate"),
            .eval_result_get_kind = try lib.require(*fn (?*anyopaque) i32, "clang_EvalResult_getKind"),
            .eval_result_get_as_long_long = try lib.require(*fn (?*anyopaque) i64, "clang_EvalResult_getAsLongLong"),
            .eval_result_is_unsigned_int = try lib.require(*fn (?*anyopaque) u32, "clang_EvalResult_isUnsignedInt"),
            .eval_result_get_as_unsigned = try lib.require(*fn (?*anyopaque) u64, "clang_EvalResult_getAsUnsigned"),
            .eval_result_get_as_double = try lib.require(*fn (?*anyopaque) f64, "clang_EvalResult_getAsDouble"),
            .eval_result_get_as_str = try lib.require(*fn (?*anyopaque) ?[*:0]const u8, "clang_EvalResult_getAsStr"),
            .eval_result_dispose = try lib.require(*fn (?*anyopaque) void, "clang_EvalResult_dispose"),
            .cursor_is_macro_function_like = try lib.require(*fn (Cursor) u32, "clang_Cursor_isMacroFunctionLike"),
            .cursor_is_macro_builtin = try lib.require(*fn (Cursor) u32, "clang_Cursor_isMacroBuiltin"),
            .get_type_spelling = try lib.require(*fn (Type) String, "clang_getTypeSpelling"),
            .type_visit_fields = try lib.require(*fn (Type, FieldVisitor, ?*anyopaque) u32, "clang_Type_visitFields"),
            .is_invalid_declaration = try lib.require(*fn (Cursor) u32, "clang_isInvalidDeclaration"),
            .get_unqualified_type = try lib.require(*fn (Type) Type, "clang_getUnqualifiedType"),
            .hash_cursor = try lib.require(*fn (Cursor) u32, "clang_hashCursor"),
            .equal_cursors = try lib.require(*fn (Cursor, Cursor) u32, "clang_equalCursors"),
            .get_inclusions = try lib.require(
                *fn (?*TranslationUnit, *fn (?*anyopaque, ?*SourceLocation, u32, ?*anyopaque) void, ?*anyopaque) void,
                "clang_getInclusions"
            ),
        };
    }

    // CXString → 从 a 分配的一份（libclang 的那份放掉）
    pub fn take(self: *const Api, a: mem.Allocator, s: String) []const u8 {
        const p = self.get_c_string(s) ?? { const outcome: []const u8 = ""; self.dispose_string(s); return outcome; };
        const outcome: []const u8 = mem.dupe(a, u8, c.span(p));
        self.dispose_string(s);
        return outcome;
    }
};

pub const Kids = struct {
    a: mem.Allocator,
    list: RawList(Cursor) = .{},
};

fn on_child(cur: Cursor, _: Cursor, data: ?*anyopaque) i32 {
    const k = data.! as *Kids;
    k.list.push(k.a, cur);
    return child_continue;
}

/// 直接的孩子
pub fn children(a: mem.Allocator, api: *const Api, parent: Cursor) []Cursor {
    var k = Kids{ .a };
    _ = api.visit_children(parent, on_child, &k as ?*anyopaque);
    return k.list.items;
}

// 载 libclang。载了就留着（同 selfhost/llvm 载 LLVM）：卸了再载又是一份新的，留着也只是占一份地址，读头文件的那边就没有要收尾的
// toolchain_root：工具链的目录（%LOCALAPPDATA%/basalt/toolchain、~/.local/share/basalt/toolchain）
pub fn open(a: mem.Allocator, toolchain_root: []const u8) ?Api {
    // 包的目录名跟 llvm/toolchain.bsl 的一样（macOS 的包是 23.1.5：23.1.7 没出 macOS 的）
    const path = if (builtin.os == .windows)
        fmt.alloc_print(a, $"{toolchain_root}/{toolchain.llvm_windows}/bin/libclang.dll")
    else if (builtin.os == .macos)
        fmt.alloc_print(a, $"{toolchain_root}/{toolchain.llvm_macos}/lib/libclang.dylib")
    else
        fmt.alloc_print(a, $"{toolchain_root}/{toolchain.llvm_linux}/lib/libclang.so");
    defer mem.free(a, path);
    var lib = sys.Library.open(path) catch return null;
    const api = Api.load(&lib) catch {
        lib.deinit();
        return null;
    };
    return api;
}
