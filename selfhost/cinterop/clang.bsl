//*
libclang 的 C 接口（读 C 头文件用，cimport.bsl）：只绑用到的几十个，运行时按名字从库里取（同 codegen/llvm.bsl 载 libLLVM）。
布局、值照 clang-c/Index.h（LLVM 23.1.7）；libclang 的 C 接口是稳定的 ABI，升级 LLVM 时对一遍这里用到的。
库在哪：Windows 是工具链里的 llvm-sdk-<版本>/bin/libclang.dll（官方包里的，tools/toolchain.ps1 -Sdk 解出来：llvm-mingw 只带 C++ 接口的
libclang-cpp），Linux 是官方包的 lib/libclang.so（tools/toolchain.sh 装的那个）。
C 的枚举翻成整数和常量（libclang 会给出这里没列的值）。
*//

import builtin;
import ..codegen.toolchain;
import std.core.c;
import std.sys;
import std.core.mem;
import std.core.fmt;

pub const version = "23.1.7"; // 和工具链里的 LLVM 一样（tools/toolchain.ps1）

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
    parse_translation_unit2_full_argv: *fn (?*anyopaque, ?[*:0]const u8, [*]const [*:0]const u8, i32, ?[*]UnsavedFile, u32, u32, *?*TranslationUnit) i32,
    dispose_translation_unit: *fn (?*TranslationUnit) void,
    get_num_diagnostics: *fn (?*TranslationUnit) u32,
    get_diagnostic: *fn (?*TranslationUnit, u32) ?*anyopaque,
    get_diagnostic_severity: *fn (?*anyopaque) i32,
    format_diagnostic: *fn (?*anyopaque, u32) String,
    dispose_diagnostic: *fn (?*anyopaque) void,
    get_translation_unit_cursor: *fn (?*TranslationUnit) Cursor,
    visit_children: *fn (Cursor, CursorVisitor, ?*anyopaque) u32,
    get_cursor_spelling: *fn (Cursor) String,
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
    get_inclusions: *fn (?*TranslationUnit, *fn (?*anyopaque, ?*SourceLocation, u32, ?*anyopaque) void, ?*anyopaque) void,

    pub fn load(lib: *const sys.Library) ?Api {
        return .{
            .create_index = lib.symbol(*fn (i32, i32) ?*anyopaque, "clang_createIndex") orelse return null,
            .dispose_index = lib.symbol(*fn (?*anyopaque) void, "clang_disposeIndex") orelse return null,
            .parse_translation_unit2_full_argv = lib.symbol(*fn (?*anyopaque, ?[*:0]const u8, [*]const [*:0]const u8, i32, ?[*]UnsavedFile, u32, u32, *?*TranslationUnit) i32, "clang_parseTranslationUnit2FullArgv") orelse return null,
            .dispose_translation_unit = lib.symbol(*fn (?*TranslationUnit) void, "clang_disposeTranslationUnit") orelse return null,
            .get_num_diagnostics = lib.symbol(*fn (?*TranslationUnit) u32, "clang_getNumDiagnostics") orelse return null,
            .get_diagnostic = lib.symbol(*fn (?*TranslationUnit, u32) ?*anyopaque, "clang_getDiagnostic") orelse return null,
            .get_diagnostic_severity = lib.symbol(*fn (?*anyopaque) i32, "clang_getDiagnosticSeverity") orelse return null,
            .format_diagnostic = lib.symbol(*fn (?*anyopaque, u32) String, "clang_formatDiagnostic") orelse return null,
            .dispose_diagnostic = lib.symbol(*fn (?*anyopaque) void, "clang_disposeDiagnostic") orelse return null,
            .get_translation_unit_cursor = lib.symbol(*fn (?*TranslationUnit) Cursor, "clang_getTranslationUnitCursor") orelse return null,
            .visit_children = lib.symbol(*fn (Cursor, CursorVisitor, ?*anyopaque) u32, "clang_visitChildren") orelse return null,
            .get_cursor_spelling = lib.symbol(*fn (Cursor) String, "clang_getCursorSpelling") orelse return null,
            .get_c_string = lib.symbol(*fn (String) ?[*:0]const u8, "clang_getCString") orelse return null,
            .dispose_string = lib.symbol(*fn (String) void, "clang_disposeString") orelse return null,
            .get_cursor_location = lib.symbol(*fn (Cursor) SourceLocation, "clang_getCursorLocation") orelse return null,
            .get_expansion_location = lib.symbol(*fn (SourceLocation, ?*?*anyopaque, ?*u32, ?*u32, ?*u32) void, "clang_getExpansionLocation") orelse return null,
            .get_file_name = lib.symbol(*fn (?*anyopaque) String, "clang_getFileName") orelse return null,
            .get_cursor_type = lib.symbol(*fn (Cursor) Type, "clang_getCursorType") orelse return null,
            .get_canonical_type = lib.symbol(*fn (Type) Type, "clang_getCanonicalType") orelse return null,
            .get_pointee_type = lib.symbol(*fn (Type) Type, "clang_getPointeeType") orelse return null,
            .is_const_qualified_type = lib.symbol(*fn (Type) u32, "clang_isConstQualifiedType") orelse return null,
            .is_volatile_qualified_type = lib.symbol(*fn (Type) u32, "clang_isVolatileQualifiedType") orelse return null,
            .get_array_size = lib.symbol(*fn (Type) i64, "clang_getArraySize") orelse return null,
            .get_array_element_type = lib.symbol(*fn (Type) Type, "clang_getArrayElementType") orelse return null,
            .type_get_size_of = lib.symbol(*fn (Type) i64, "clang_Type_getSizeOf") orelse return null,
            .type_get_align_of = lib.symbol(*fn (Type) i64, "clang_Type_getAlignOf") orelse return null,
            .cursor_get_offset_of_field = lib.symbol(*fn (Cursor) i64, "clang_Cursor_getOffsetOfField") orelse return null,
            .cursor_is_bit_field = lib.symbol(*fn (Cursor) u32, "clang_Cursor_isBitField") orelse return null,
            .get_type_declaration = lib.symbol(*fn (Type) Cursor, "clang_getTypeDeclaration") orelse return null,
            .get_typedef_decl_underlying_type = lib.symbol(*fn (Cursor) Type, "clang_getTypedefDeclUnderlyingType") orelse return null,
            .get_enum_decl_integer_type = lib.symbol(*fn (Cursor) Type, "clang_getEnumDeclIntegerType") orelse return null,
            .get_enum_constant_decl_value = lib.symbol(*fn (Cursor) i64, "clang_getEnumConstantDeclValue") orelse return null,
            .get_enum_constant_decl_unsigned_value = lib.symbol(*fn (Cursor) u64, "clang_getEnumConstantDeclUnsignedValue") orelse return null,
            .get_canonical_cursor = lib.symbol(*fn (Cursor) Cursor, "clang_getCanonicalCursor") orelse return null,
            .get_cursor_definition = lib.symbol(*fn (Cursor) Cursor, "clang_getCursorDefinition") orelse return null,
            .cursor_is_null = lib.symbol(*fn (Cursor) i32, "clang_Cursor_isNull") orelse return null,
            .cursor_is_anonymous = lib.symbol(*fn (Cursor) u32, "clang_Cursor_isAnonymous") orelse return null,
            .type_get_named_type = lib.symbol(*fn (Type) Type, "clang_Type_getNamedType") orelse return null,
            .type_get_modified_type = lib.symbol(*fn (Type) Type, "clang_Type_getModifiedType") orelse return null,
            .get_result_type = lib.symbol(*fn (Type) Type, "clang_getResultType") orelse return null,
            .get_num_arg_types = lib.symbol(*fn (Type) i32, "clang_getNumArgTypes") orelse return null,
            .get_arg_type = lib.symbol(*fn (Type, u32) Type, "clang_getArgType") orelse return null,
            .is_function_type_variadic = lib.symbol(*fn (Type) u32, "clang_isFunctionTypeVariadic") orelse return null,
            .cursor_get_num_arguments = lib.symbol(*fn (Cursor) i32, "clang_Cursor_getNumArguments") orelse return null,
            .cursor_get_argument = lib.symbol(*fn (Cursor, u32) Cursor, "clang_Cursor_getArgument") orelse return null,
            .cursor_get_storage_class = lib.symbol(*fn (Cursor) i32, "clang_Cursor_getStorageClass") orelse return null,
            .cursor_is_function_inlined = lib.symbol(*fn (Cursor) u32, "clang_Cursor_isFunctionInlined") orelse return null,
            .get_cursor_tls_kind = lib.symbol(*fn (Cursor) i32, "clang_getCursorTLSKind") orelse return null,
            .cursor_evaluate = lib.symbol(*fn (Cursor) ?*anyopaque, "clang_Cursor_Evaluate") orelse return null,
            .eval_result_get_kind = lib.symbol(*fn (?*anyopaque) i32, "clang_EvalResult_getKind") orelse return null,
            .eval_result_get_as_long_long = lib.symbol(*fn (?*anyopaque) i64, "clang_EvalResult_getAsLongLong") orelse return null,
            .eval_result_is_unsigned_int = lib.symbol(*fn (?*anyopaque) u32, "clang_EvalResult_isUnsignedInt") orelse return null,
            .eval_result_get_as_unsigned = lib.symbol(*fn (?*anyopaque) u64, "clang_EvalResult_getAsUnsigned") orelse return null,
            .eval_result_get_as_double = lib.symbol(*fn (?*anyopaque) f64, "clang_EvalResult_getAsDouble") orelse return null,
            .eval_result_get_as_str = lib.symbol(*fn (?*anyopaque) ?[*:0]const u8, "clang_EvalResult_getAsStr") orelse return null,
            .eval_result_dispose = lib.symbol(*fn (?*anyopaque) void, "clang_EvalResult_dispose") orelse return null,
            .cursor_is_macro_function_like = lib.symbol(*fn (Cursor) u32, "clang_Cursor_isMacroFunctionLike") orelse return null,
            .cursor_is_macro_builtin = lib.symbol(*fn (Cursor) u32, "clang_Cursor_isMacroBuiltin") orelse return null,
            .get_type_spelling = lib.symbol(*fn (Type) String, "clang_getTypeSpelling") orelse return null,
            .type_visit_fields = lib.symbol(*fn (Type, FieldVisitor, ?*anyopaque) u32, "clang_Type_visitFields") orelse return null,
            .is_invalid_declaration = lib.symbol(*fn (Cursor) u32, "clang_isInvalidDeclaration") orelse return null,
            .get_unqualified_type = lib.symbol(*fn (Type) Type, "clang_getUnqualifiedType") orelse return null,
            .hash_cursor = lib.symbol(*fn (Cursor) u32, "clang_hashCursor") orelse return null,
            .equal_cursors = lib.symbol(*fn (Cursor, Cursor) u32, "clang_equalCursors") orelse return null,
            .get_inclusions = lib.symbol(*fn (?*TranslationUnit, *fn (?*anyopaque, ?*SourceLocation, u32, ?*anyopaque) void, ?*anyopaque) void, "clang_getInclusions") orelse return null,
        };
    }

    // CXString → 从 a 分配的一份（libclang 的那份放掉）
    pub fn take(self: *const Api, a: mem.Allocator, s: String) []const u8 {
        const outcome: []const u8 = finish: {
            const p = self.get_c_string(s) orelse break :finish "";
            break :finish mem.dupe(a, u8, c.span(p)).!;
        };
        self.dispose_string(s);
        return outcome;
    }
};

// 载进来的 libclang
pub const Clang = struct {
    lib: sys.Library,
    api: Api,

    // toolchain_root：工具链的目录（%LOCALAPPDATA%/basalt/toolchain、~/.local/share/basalt/toolchain）
    pub fn open(a: mem.Allocator, toolchain_root: []const u8) ?Clang {
        // 包的目录名跟 codegen/toolchain.bsl 的一样（macOS 的包是 23.1.5：23.1.7 没出 macOS 的）
        const path = if (builtin.os == .windows)
            fmt.alloc_print(a, $"{toolchain_root}/llvm-sdk-{version}/bin/libclang.dll").!
        else if (builtin.os == .macos)
            fmt.alloc_print(a, $"{toolchain_root}/{toolchain.llvm_macos}/lib/libclang.dylib").!
        else
            fmt.alloc_print(a, $"{toolchain_root}/{toolchain.llvm_linux}/lib/libclang.so").!;
        const outcome: ?Clang = finish: {
            var lib = sys.Library.open(path) catch break :finish null;
            const api = Api.load(&lib) orelse {
                lib.deinit();
                break :finish null;
            };
            break :finish .{ .lib, .api };
        };
        mem.free(a, path);
        return outcome;
    }

    pub fn deinit(self: *Clang) void {
        self.lib.deinit();
    }
};
