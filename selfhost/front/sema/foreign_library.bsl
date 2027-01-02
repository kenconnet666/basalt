//*
照别的语言的标准库写的调用：strconv.Atoi(s)、strings.Split(s, ",")、os.path.join(a, b)、JSON.parse(text)。
这里没有那个模块，做同一件事的写法不一样：说整句怎么写，实参够的话带改法。一条一行，加一条只加一行。
*//

import std.core.fmt;
import std.core.mem;
import std.core.collections.{List};
import std.core.text.ascii;
import basalt.syntax.ast;
import .body.{Body, rep, fix};
import .checker.{Span, Checker};
import .exprs.{n_text};
import .lookup.{module_named};
import .calls.{mem_allocator};
import .foreign_calls.{visible_allocator};

/// ours 里 $0、$1 是照写的第几个实参，$a 是手边的分配器（没有的写 a），会失败的带着 try（前面已经写了 try 的不再添）；from 是要 import 的，空的是不用
const Call = struct { names: []const []const u8, ours: []const u8, from: []const u8 = "" };
// 一句话说不成一个式子的：要先造个什么、有几步
const Said = struct { names: []const []const u8, how: []const u8 };
const calls = [_]Call{
    .{
        .names = &.{ "Math.max", "Math.Max" },
        .ours = "#max($0, $1)"
    },
    .{
        .names = &.{ "Math.min", "Math.Min" },
        .ours = "#min($0, $1)"
    },
    .{
        .names = &.{ "Math.abs", "Math.Abs" },
        .ours = "#abs($0)"
    },
    .{
        .names = &.{ "Math.floor", "Math.Floor" },
        .ours = "#floor($0)"
    },
    .{
        .names = &.{ "Math.ceil", "Math.Ceiling" },
        .ours = "#ceil($0)"
    },
    .{
        .names = &.{ "Math.round", "Math.Round", "Math.rint" },
        .ours = "#round($0)"
    },
    .{
        .names = &.{ "Math.trunc", "Math.Truncate" },
        .ours = "#trunc($0)"
    },
    .{
        .names = &.{ "Math.sqrt", "Math.Sqrt" },
        .ours = "#sqrt($0)"
    },
    .{
        .names = &.{ "Math.pow", "Math.Pow" },
        .ours = "#pow($0, $1)"
    },
    .{
        .names = &.{ "Math.sin", "Math.Sin" },
        .ours = "#sin($0)"
    },
    .{
        .names = &.{ "Math.cos", "Math.Cos" },
        .ours = "#cos($0)"
    },
    .{
        .names = &.{ "Math.tan", "Math.Tan" },
        .ours = "#tan($0)"
    },
    .{
        .names = &.{ "Math.atan2", "Math.Atan2" },
        .ours = "#atan2($0, $1)"
    },
    .{
        .names = &.{ "Math.exp", "Math.Exp" },
        .ours = "#exp($0)"
    },
    .{
        .names = &.{ "Math.log", "Math.Log" },
        .ours = "#log($0)"
    },
    .{
        .names = &.{ "Math.log2", "Math.Log2" },
        .ours = "#log2($0)"
    },
    .{
        .names = &.{ "Math.log10", "Math.Log10" },
        .ours = "#log10($0)"
    },
    .{
        .names = &.{"Math.hypot"},
        .ours = "math.hypot($0, $1)",
        .from = "std.core.math"
    },
    .{
        .names = &.{ "Math.sign", "Math.Sign", "Math.signum" },
        .ours = "$0.sign()"
    },
    .{
        .names = &.{ "Math.cbrt", "Math.Cbrt" },
        .ours = "#pow($0, 1.0 / 3.0)"
    },
    .{
        .names = &.{ "Math.clz32", "Integer.numberOfLeadingZeros" },
        .ours = "$0.leading_zeros()"
    },
    .{
        .names = &.{ "Math.Clamp", "Math.clamp" },
        .ours = "$0.clamp($1, $2)"
    },
    .{
        .names = &.{"Math.floorMod"},
        .ours = "$0.wrap($1)"
    },
    .{
        .names = &.{"Math.floorDiv"},
        .ours = "$0.div_floor($1)"
    },
    .{
        .names = &.{ "math.isnan", "math.IsNaN", "Number.isNaN", "Double.isNaN", "isNaN", "float.IsNaN" },
        .ours = "$0.is_nan()"
    },
    .{
        .names = &.{ "Number.isFinite", "isFinite", "math.isfinite", "Double.isFinite" },
        .ours = "$0.is_finite()"
    },
    .{
        .names = &.{"math.isqrt"},
        .ours = "#sqrt($0 as f64) as u32"
    },
    .{
        .names = &.{"math.prod"},
        .ours = "seq.items($0).product()",
        .from = "std.core.seq"
    },
    .{
        .names = &.{ "Number.isInteger", "float.is_integer" },
        .ours = "$0 == #floor($0)"
    },
    .{
        .names = &.{
            "Integer.parseInt", "Integer.valueOf", "Number.parseInt", "Int32.Parse", "int.Parse", "Convert.ToInt32",
            "Long.parseLong", "Convert.ToInt64"
        },
        .ours = "try fmt.parse_int(i32, $0)",
        .from = "std.core.fmt"
    },
    .{
        .names = &.{
            "Double.parseDouble", "Float.parseFloat", "Number.parseFloat", "Double.Parse", "double.Parse",
            "Convert.ToDouble"
        },
        .ours = "try fmt.parse_float(f64, $0)",
        .from = "std.core.fmt"
    },
    .{
        .names = &.{ "Boolean.parseBoolean", "strconv.ParseBool", "bool.Parse", "Convert.ToBoolean" },
        .ours = "$0 == \"true\""
    },
    .{
        .names = &.{ "Integer.toHexString", "Long.toHexString" },
        .ours = "fmt.alloc_print($a, $\"{$0:x}\")",
        .from = "std.core.fmt"
    },
    .{
        .names = &.{"Integer.toBinaryString"},
        .ours = "fmt.alloc_print($a, $\"{$0:b}\")",
        .from = "std.core.fmt"
    },
    .{
        .names = &.{ "String.valueOf", "Convert.ToString", "strconv.FormatFloat", "Double.toString" },
        .ours = "fmt.alloc_print($a, $\"{$0}\")",
        .from = "std.core.fmt"
    },
    .{
        .names = &.{"strconv.Quote"},
        .ours = "fmt.alloc_print($a, $\"{$0:?}\")",
        .from = "std.core.fmt"
    },
    .{
        .names = &.{ "Integer.bitCount", "bits.OnesCount" },
        .ours = "$0.count_ones()"
    },
    .{
        .names = &.{ "Character.isDigit", "unicode.IsDigit", "char.IsDigit" },
        .ours = "ascii.is_digit($0)",
        .from = "std.core.text.ascii"
    },
    .{
        .names = &.{ "Character.isLetter", "unicode.IsLetter", "char.IsLetter" },
        .ours = "ascii.is_alpha($0)",
        .from = "std.core.text.ascii"
    },
    .{
        .names = &.{ "Character.isWhitespace", "unicode.IsSpace", "char.IsWhiteSpace" },
        .ours = "ascii.is_space($0)",
        .from = "std.core.text.ascii"
    },
    .{
        .names = &.{ "Character.toUpperCase", "unicode.ToUpper", "char.ToUpper" },
        .ours = "ascii.to_upper($0)",
        .from = "std.core.text.ascii"
    },
    .{
        .names = &.{ "Character.toLowerCase", "unicode.ToLower", "char.ToLower" },
        .ours = "ascii.to_lower($0)",
        .from = "std.core.text.ascii"
    },
    .{
        .names = &.{"Character.getNumericValue"},
        .ours = "ascii.digit_value($0)",
        .from = "std.core.text.ascii"
    },
    .{
        .names = &.{ "String.join", "String.Join" },
        .ours = "$1.join($a, $0)"
    },
    .{
        .names = &.{"strings.Join"},
        .ours = "$0.join($a, $1)"
    },
    .{
        .names = &.{ "String.IsNullOrEmpty", "string.IsNullOrEmpty" },
        .ours = "$0.len == 0"
    },
    .{
        .names = &.{"strings.Replace"},
        .ours = "$0.replace($a, $1, $2)"
    },
    .{
        .names = &.{"strings.EqualFold"},
        .ours = "$0.eql_ignore_case($1)"
    },
    .{
        .names = &.{"strings.ContainsAny"},
        .ours = "$0.index_of_any($1) != null"
    },
    .{
        .names = &.{"utf8.RuneCountInString"},
        .ours = "text.count($0)",
        .from = "std.core.text"
    },
    .{
        .names = &.{"utf8.ValidString"},
        .ours = "text.first_invalid($0) == null",
        .from = "std.core.text"
    },
    .{
        .names = &.{
            "encodeURIComponent", "encodeURI", "url.QueryEscape", "urllib.parse.quote", "Uri.EscapeDataString",
            "URLEncoder.encode"
        },
        .ours = "url.encode($a, $0)",
        .from = "std.core.text.url"
    },
    .{
        .names = &.{
            "decodeURIComponent", "decodeURI", "url.QueryUnescape", "urllib.parse.unquote", "Uri.UnescapeDataString",
            "URLDecoder.decode"
        },
        .ours = "try url.decode($a, $0)",
        .from = "std.core.text.url"
    },
    .{
        .names = &.{ "btoa", "base64.b64encode", "Convert.ToBase64String" },
        .ours = "base64.encode_alloc($a, $0)",
        .from = "std.core.base64"
    },
    .{
        .names = &.{ "atob", "base64.b64decode", "Convert.FromBase64String" },
        .ours = "try base64.decode_alloc($a, $0)",
        .from = "std.core.base64"
    },
    .{
        .names = &.{ "hex.EncodeToString", "binascii.hexlify", "Convert.ToHexString" },
        .ours = "hex.encode_alloc($a, $0)",
        .from = "std.core.hex"
    },
    .{
        .names = &.{ "hex.DecodeString", "binascii.unhexlify", "Convert.FromHexString" },
        .ours = "try hex.decode_alloc($a, $0)",
        .from = "std.core.hex"
    },
    .{
        .names = &.{ "JsonSerializer.Serialize", "JsonConvert.SerializeObject", "pickle.dumps" },
        .ours = "try json.to_text($a, $0)",
        .from = "std.core.json"
    },
    .{
        .names = &.{ "JsonSerializer.Deserialize", "JsonConvert.DeserializeObject", "pickle.loads" },
        .ours = "try json.parse(T, $a, $0)",
        .from = "std.core.json"
    },
    .{
        .names = &.{"Arrays.toString"},
        .ours = "fmt.alloc_print($a, $\"{$0:?}\")",
        .from = "std.core.fmt"
    },
    .{
        .names = &.{ "Arrays.fill", "Array.Fill" },
        .ours = "$0.fill($1)"
    },
    .{
        .names = &.{"Arrays.copyOf"},
        .ours = "$0[0..$1].dupe($a)"
    },
    .{
        .names = &.{"Arrays.copyOfRange"},
        .ours = "$0[$1..$2].dupe($a)"
    },
    .{
        .names = &.{ "Arrays.equals", "slices.Equal" },
        .ours = "$0.eql($1)"
    },
    .{
        .names = &.{ "bytes.Equal", "Objects.equals", "reflect.DeepEqual" },
        .ours = "$0 == $1"
    },
    .{
        .names = &.{ "Arrays.stream", "Stream.of" },
        .ours = "seq.items($0)",
        .from = "std.core.seq"
    },
    .{
        .names = &.{ "Collections.reverse", "slices.Reverse", "Array.Reverse" },
        .ours = "$0.reverse()"
    },
    .{
        .names = &.{ "Collections.max", "slices.Max" },
        .ours = "$0.max()"
    },
    .{
        .names = &.{ "Collections.min", "slices.Min" },
        .ours = "$0.min()"
    },
    .{
        .names = &.{"Array.Sort"},
        .ours = "$0.sort()"
    },
    .{
        .names = &.{"slices.Contains"},
        .ours = "$0.contains($1)"
    },
    .{
        .names = &.{ "slices.Index", "Array.IndexOf" },
        .ours = "$0.index_of($1)"
    },
    .{
        .names = &.{ "slices.Clone", "Array.from" },
        .ours = "$0.dupe($a)"
    },
    .{
        .names = &.{ "slices.BinarySearch", "Arrays.binarySearch", "Array.BinarySearch" },
        .ours = "$0.binary_search($1)"
    },
    .{
        .names = &.{ "bisect.bisect_left", "bisect.bisect" },
        .ours = "$0.lower_bound($1)"
    },
    .{
        .names = &.{"bisect.bisect_right"},
        .ours = "$0.upper_bound($1)"
    },
    .{
        .names = &.{"statistics.mean"},
        .ours = "$0.avg()"
    },
    .{
        .names = &.{"statistics.stdev"},
        .ours = "$0.stddev()"
    },
    .{
        .names = &.{"itertools.chain"},
        .ours = "seq.items($0).chain($1)",
        .from = "std.core.seq"
    },
    .{
        .names = &.{"IntStream.range"},
        .ours = "seq.range($0, $1)",
        .from = "std.core.seq"
    },
    .{
        .names = &.{"collections.Counter"},
        .ours = "seq.items($0).count_by($a, |x| => x)",
        .from = "std.core.seq"
    },
    .{
        .names = &.{"maps.Keys"},
        .ours = "$0.keys($a)"
    },
    .{
        .names = &.{"maps.Values"},
        .ours = "$0.values($a)"
    },
    .{
        .names = &.{"maps.Clone"},
        .ours = "$0.clone($a)"
    },
    .{
        .names = &.{"Objects.hash"},
        .ours = "#hash($0)"
    },
    .{
        .names = &.{"Enum.Parse"},
        .ours = "fmt.parse_enum(E, $0)",
        .from = "std.core.fmt"
    },
    .{
        .names = &.{"reflect.TypeOf"},
        .ours = "#TypeOf($0)"
    },
    .{
        .names = &.{
            "File.ReadAllText", "File.ReadAllBytes", "Files.readString", "Files.readAllBytes", "fs.read_to_string"
        },
        .ours = "try io.read_file(io.blocking(), $a, $0)",
        .from = "std.io"
    },
    .{
        .names = &.{ "File.WriteAllText", "File.WriteAllBytes", "Files.writeString", "Files.write" },
        .ours = "try io.write_file(io.blocking(), $0, $1)",
        .from = "std.io"
    },
    .{
        .names = &.{ "File.Exists", "Files.exists", "os.path.lexists" },
        .ours = "io.exists(io.blocking(), $0)",
        .from = "std.io"
    },
    .{
        .names = &.{ "os.path.isdir", "Directory.Exists", "Files.isDirectory" },
        .ours = "io.is_dir(io.blocking(), $0)",
        .from = "std.io"
    },
    .{
        .names = &.{ "File.Delete", "Files.delete", "Files.deleteIfExists", "fs.rmSync" },
        .ours = "try io.blocking().delete($0)",
        .from = "std.io"
    },
    .{
        .names = &.{ "shutil.copy", "shutil.copyfile", "shutil.copy2", "File.Copy", "Files.copy", "fs.copyFileSync" },
        .ours = "try io.copy_file(io.blocking(), $0, $1)",
        .from = "std.io"
    },
    .{
        .names = &.{
            "os.rename", "os.replace", "os.Rename", "shutil.move", "File.Move", "Files.move", "fs.renameSync"
        },
        .ours = "try io.blocking().rename($0, $1)",
        .from = "std.io"
    },
    .{
        .names = &.{ "os.stat", "os.Stat", "os.lstat", "fs.statSync", "File.GetAttributes" },
        .ours = "try io.blocking().stat($0)",
        .from = "std.io"
    },
    .{
        .names = &.{ "shutil.rmtree", "os.RemoveAll", "Directory.Delete", "fs.rmdirSync" },
        .ours = "try io.blocking().delete_tree($a, $0)",
        .from = "std.io"
    },
    .{
        .names = &.{
            "os.walk", "filepath.Walk", "filepath.WalkDir", "Directory.GetFiles", "Directory.EnumerateFiles",
            "Files.walk"
        },
        .ours = "try io.walk_files(io.blocking(), $a, $0, null)",
        .from = "std.io"
    },
    .{
        .names = &.{ "Directory.CreateDirectory", "Files.createDirectories", "Files.createDirectory" },
        .ours = "try io.blocking().make_path($0)",
        .from = "std.io"
    },
    .{
        .names = &.{"Files.list"},
        .ours = "try io.blocking().read_dir($a, $0)",
        .from = "std.io"
    },
    .{
        .names = &.{ "File.open", "File.OpenRead" },
        .ours = "try io.blocking().open($0, .{})",
        .from = "std.io"
    },
    .{
        .names = &.{ "File.create", "File.Create" },
        .ours = "try io.blocking().create($0)",
        .from = "std.io"
    },
    .{
        .names = &.{ "Path.Combine", "Path.Join" },
        .ours = "io.path.join($a, $0, $1)",
        .from = "std.io"
    },
    .{
        .names = &.{ "Path.GetExtension", "path.extname", "filepath.Ext", "os.path.splitext" },
        .ours = "io.path.extension($0)",
        .from = "std.io"
    },
    .{
        .names = &.{"Path.GetFileName"},
        .ours = "io.path.file_name($0)",
        .from = "std.io"
    },
    .{
        .names = &.{"Path.GetFileNameWithoutExtension"},
        .ours = "io.path.stem($0)",
        .from = "std.io"
    },
    .{
        .names = &.{"Path.GetDirectoryName"},
        .ours = "io.path.parent($0)",
        .from = "std.io"
    },
    .{
        .names = &.{ "os.path.abspath", "os.path.realpath", "filepath.Abs", "path.resolve", "Path.GetFullPath" },
        .ours = "try io.path.absolute($a, $0)",
        .from = "std.io"
    },
    .{
        .names = &.{ "os.path.normpath", "filepath.Clean", "path.normalize" },
        .ours = "io.path.normalize($a, $0)",
        .from = "std.io"
    },
    .{
        .names = &.{"os.path.expanduser"},
        .ours = "try io.path.home_dir($a)",
        .from = "std.io"
    },
    .{
        .names = &.{ "os.getcwd", "os.Getwd", "process.cwd", "Directory.GetCurrentDirectory" },
        .ours = "try process.cwd($a)",
        .from = "std.io.process"
    },
    .{
        .names = &.{ "os.getpid", "os.Getpid" },
        .ours = "process.id()",
        .from = "std.io.process"
    },
    .{
        .names = &.{"os.system"},
        .ours = "try process.run(io.blocking(), $a, process.shell($0))",
        .from = "std.io.process"
    },
    .{
        .names = &.{ "System.getenv", "Environment.GetEnvironmentVariable" },
        .ours = "try process.env_var($a, $0)",
        .from = "std.io.process"
    },
    .{
        .names = &.{"Environment.Exit"},
        .ours = "process.exit($0)",
        .from = "std.io.process"
    },
    .{
        .names = &.{ "os.Hostname", "socket.gethostname" },
        .ours = "try system.hostname($a)",
        .from = "std.io.system"
    },
    .{
        .names = &.{ "runtime.NumCPU", "os.cpu_count", "runtime.GOMAXPROCS" },
        .ours = "thread.cpu_count()",
        .from = "std.thread"
    },
    .{
        .names = &.{ "System.nanoTime", "time.monotonic", "process.hrtime", "Stopwatch.StartNew" },
        .ours = "time.Instant.now()",
        .from = "std.core.time"
    },
    .{
        .names = &.{ "datetime.now", "datetime.today", "LocalDateTime.now" },
        .ours = "DateTime.now_local()",
        .from = "std.core.time.{DateTime}"
    },
    .{
        .names = &.{"datetime.utcnow"},
        .ours = "DateTime.now_utc()",
        .from = "std.core.time.{DateTime}"
    },
    .{
        .names = &.{ "LocalDate.now", "date.today" },
        .ours = "Date.today()",
        .from = "std.core.time.{Date}"
    },
    .{
        .names = &.{"System.currentTimeMillis"},
        .ours = "DateTime.now_utc().to_unix_ms()",
        .from = "std.core.time.{DateTime}"
    },
    .{
        .names = &.{ "TimeSpan.FromSeconds", "Duration.ofSeconds" },
        .ours = "Duration.from_secs($0)",
        .from = "std.core.time.{Duration}"
    },
    .{
        .names = &.{ "TimeSpan.FromMilliseconds", "Duration.ofMillis" },
        .ours = "Duration.from_ms($0)",
        .from = "std.core.time.{Duration}"
    },
    .{
        .names = &.{ "TimeSpan.FromMinutes", "Duration.ofMinutes" },
        .ours = "Duration.from_minutes($0)",
        .from = "std.core.time.{Duration}"
    },
    .{
        .names = &.{ "TimeSpan.FromHours", "Duration.ofHours" },
        .ours = "Duration.from_hours($0)",
        .from = "std.core.time.{Duration}"
    },
    .{
        .names = &.{ "TimeSpan.FromDays", "Duration.ofDays" },
        .ours = "Duration.from_days($0)",
        .from = "std.core.time.{Duration}"
    },
    .{
        .names = &.{ "hashlib.sha256", "sha256.Sum256", "SHA256.HashData" },
        .ours = "crypto.Sha256.hash($0)",
        .from = "std.crypto"
    },
    .{
        .names = &.{ "hashlib.sha1", "sha1.Sum" },
        .ours = "crypto.Sha1.hash($0)",
        .from = "std.crypto"
    },
    .{
        .names = &.{ "hashlib.md5", "md5.Sum", "MD5.HashData" },
        .ours = "crypto.Md5.hash($0)",
        .from = "std.crypto"
    },
    .{
        .names = &.{ "hashlib.sha512", "sha512.Sum512" },
        .ours = "crypto.Sha512.hash($0)",
        .from = "std.crypto"
    },
    .{
        .names = &.{ "secrets.token_hex", "secrets.token_urlsafe", "crypto.randomBytes" },
        .ours = "crypto.random_token($a)",
        .from = "std.crypto"
    },
    .{
        .names = &.{ "crypto.randomUUID", "uuid.uuid4", "uuid.New", "UUID.randomUUID", "Guid.NewGuid", "uuid.v4" },
        .ours = "crypto.uuid_v4()",
        .from = "std.crypto"
    },
    // 数字和文字
    .{ .names = &.{"strconv.Atoi"}, .ours = "try fmt.parse_int(i32, $0)", .from = "std.core.fmt" },
    .{
        .names = &.{ "strconv.ParseInt", "strconv.ParseUint" },
        .ours = "try fmt.parse_int(i64, $0, $1)",
        .from = "std.core.fmt"
    },
    .{ .names = &.{"strconv.ParseFloat"}, .ours = "try fmt.parse_float(f64, $0)", .from = "std.core.fmt" },
    .{
        .names = &.{ "strconv.Itoa", "strconv.FormatInt", "Integer.toString" },
        .ours = "fmt.alloc_print($a, $\"{$0}\")",
        .from = "std.core.fmt"
    },
    .{ .names = &.{"strings.Split"}, .ours = "$0.split($1)" },
    .{ .names = &.{"strings.Fields"}, .ours = "$0.split_whitespace()" },
    .{ .names = &.{"strings.Contains"}, .ours = "$0.contains($1)" },
    .{ .names = &.{"strings.HasPrefix"}, .ours = "$0.starts_with($1)" },
    .{ .names = &.{"strings.HasSuffix"}, .ours = "$0.ends_with($1)" },
    .{ .names = &.{"strings.TrimPrefix"}, .ours = "$0.strip_prefix($1) ?? $0" },
    .{ .names = &.{"strings.TrimSuffix"}, .ours = "$0.strip_suffix($1) ?? $0" },
    .{ .names = &.{"strings.TrimSpace"}, .ours = "$0.trim()" },
    .{ .names = &.{"strings.Trim"}, .ours = "$0.trim($1)" },
    .{ .names = &.{"strings.Index"}, .ours = "$0.index_of($1)" },
    .{ .names = &.{"strings.LastIndex"}, .ours = "$0.last_index_of($1)" },
    .{ .names = &.{"strings.Count"}, .ours = "$0.count($1)" },
    .{ .names = &.{"strings.ReplaceAll"}, .ours = "$0.replace($a, $1, $2)" },
    .{ .names = &.{"strings.Repeat"}, .ours = "$0.repeat($a, $1)" },
    .{ .names = &.{"strings.ToLower"}, .ours = "try text.to_lower($a, $0)", .from = "std.core.text" },
    .{ .names = &.{"strings.ToUpper"}, .ours = "try text.to_upper($a, $0)", .from = "std.core.text" },
    .{
        .names = &.{ "JSON.parse", "json.loads", "json.load" },
        .ours = "try json.parse(T, $a, $0)",
        .from = "std.core.json"
    },
    .{
        .names = &.{ "JSON.stringify", "json.dumps", "json.Marshal" },
        .ours = "try json.to_text($a, $0)",
        .from = "std.core.json"
    },
    // 文件、路径、进程
    .{
        .names = &.{ "os.ReadFile", "ioutil.ReadFile", "fs.readFileSync" },
        .ours = "try io.read_file(io.blocking(), $a, $0)",
        .from = "std.io"
    },
    .{
        .names = &.{ "os.WriteFile", "ioutil.WriteFile", "fs.writeFileSync" },
        .ours = "try io.write_file(io.blocking(), $0, $1)",
        .from = "std.io"
    },
    .{ .names = &.{ "os.Open", "os.open" }, .ours = "try io.blocking().open($0, .{})", .from = "std.io" },
    .{ .names = &.{"os.Create"}, .ours = "try io.blocking().create($0)", .from = "std.io" },
    .{
        .names = &.{ "os.Remove", "os.remove", "os.unlink", "fs.unlinkSync" },
        .ours = "try io.blocking().delete($0)",
        .from = "std.io"
    },
    .{
        .names = &.{ "os.MkdirAll", "os.makedirs", "os.Mkdir", "os.mkdir", "fs.mkdirSync" },
        .ours = "try io.blocking().make_path($0)",
        .from = "std.io"
    },
    .{
        .names = &.{ "os.ReadDir", "os.listdir", "os.scandir", "fs.readdirSync" },
        .ours = "try io.blocking().read_dir($a, $0)",
        .from = "std.io"
    },
    .{
        .names = &.{ "os.path.exists", "os.path.isfile", "fs.existsSync" },
        .ours = "io.exists(io.blocking(), $0)",
        .from = "std.io"
    },
    .{
        .names = &.{ "os.path.join", "filepath.Join", "path.Join", "path.join" },
        .ours = "io.path.join($a, $0, $1)",
        .from = "std.io"
    },
    .{
        .names = &.{ "os.path.dirname", "filepath.Dir", "path.dirname" },
        .ours = "io.path.parent($0)",
        .from = "std.io"
    },
    .{
        .names = &.{ "os.path.basename", "filepath.Base", "path.basename" },
        .ours = "io.path.file_name($0)",
        .from = "std.io"
    },
    .{
        .names = &.{ "os.Getenv", "os.getenv", "os.environ.get", "std.getenv" },
        .ours = "try process.env_var($a, $0)",
        .from = "std.io.process"
    },
    .{ .names = &.{ "os.Exit", "sys.exit", "System.exit" }, .ours = "process.exit($0)", .from = "std.io.process" },
    // 时间、线程、排序
    .{
        .names = &.{ "time.Now", "time.time", "time.perf_counter", "performance.now", "Date.now" },
        .ours = "time.Instant.now()",
        .from = "std.core.time"
    },
    .{ .names = &.{"time.Since"}, .ours = "$0.elapsed()" },
    .{
        .names = &.{ "time.Sleep", "Thread.sleep", "time.sleep" },
        .ours = "thread.sleep(.from_ms(100))",
        .from = "std.thread"
    },
    .{ .names = &.{ "sort.Ints", "sort.Strings", "sort.Float64s", "Arrays.sort", "slices.Sort" }, .ours = "$0.sort()" },
    .{
        .names = &.{ "sort.Slice", "Collections.sort", "slices.SortFunc" },
        .ours = "$0.sort_by(|x, y| => x.name < y.name)"
    }
};

const said = [_]Said{
    .{
        .names = &.{"sort.Search"},
        .how = "it's a method of slices: 'xs.partition_point(|x| => x < y)', for a value 'xs.lower_bound(y)'"
    },
    .{
        .names = &.{ "Debug.WriteLine", "Trace.WriteLine" },
        .how = "printing is 'io.eprintln($\"{x}\")' (import std.io), a line of the log 'log.debug($\"…\")' (import std.diag.log)"
    },
    .{
        .names = &.{ "fractions.Fraction", "big.NewRat" },
        .how = "fractions of whole numbers of any size are 'RatBig' of std.core.math (import std.core.math.{RatBig})"
    },
    .{
        .names = &.{"crypto.createHash"},
        .how = "'const d = crypto.Sha256.hash(data);', printed as text with '$\"{d:x}\"' (import std.crypto)"
    },
    .{
        .names = &.{"process.nextTick"},
        .how = "what comes later is a task of an 'io.Group': 'try group.spawn(|| => { … });' (import std.io)"
    },
    .{
        .names = &.{ "process.memoryUsage", "psutil.virtual_memory", "runtime.ReadMemStats" },
        .how = "how much memory the machine has is 'try system.memory()' (import std.io.system); what a program holds is looked at with 'basalt heap'"
    },
    .{
        .names = &.{ "random.random", "rand.Float64", "Math.random" },
        .how = "'rng.float()' is in [0, 1), rng a generator you hold: 'var rng = random.Random.init(io.random_seed());' (import std.core.random, std.io)"
    },
    .{
        .names = &.{ "random.randint", "random.randrange", "rand.Intn", "rand.Int", "rand.Int31n", "Random.Next" },
        .how = "'rng.range(i32, 1, 7)' is one of 1 … 6, rng a generator you hold: 'var rng = random.Random.init(io.random_seed());' (import std.core.random, std.io)"
    },
    .{
        .names = &.{"random.uniform"},
        .how = "'rng.range(f64, lo, hi)' is in [lo, hi), rng a generator you hold: 'var rng = random.Random.init(io.random_seed());' (import std.core.random, std.io)"
    },
    .{
        .names = &.{"random.choice"},
        .how = "'rng.pick(xs)' is one of them (null when there are none), rng a generator you hold: 'var rng = random.Random.init(io.random_seed());' (import std.core.random, std.io)"
    },
    .{
        .names = &.{ "random.shuffle", "rand.Shuffle", "Collections.shuffle" },
        .how = "'rng.shuffle(xs)' does it in place, rng a generator you hold: 'var rng = random.Random.init(io.random_seed());' (import std.core.random, std.io)"
    },
    .{
        .names = &.{"random.sample"},
        .how = "'rng.sample(a, xs, n)' takes n different ones, rng a generator you hold: 'var rng = random.Random.init(io.random_seed());' (import std.core.random, std.io)"
    },
    .{
        .names = &.{ "random.seed", "rand.Seed", "rand.NewSource" },
        .how = "the same numbers every run come from 'random.Random.init(42)' (import std.core.random)"
    },
    .{
        .names = &.{"ThreadLocalRandom.current"},
        .how = "'rng.range(i32, 1, 7)', rng a generator you hold: 'var rng = random.Random.init(io.random_seed());' (import std.core.random, std.io)"
    },
    .{
        .names = &.{ "re.search", "re.match", "re.fullmatch", "Regex.Match", "Regex.IsMatch", "regexp.MatchString" },
        .how = "'var re = try regex.compile(a, \"[0-9]+\"); defer re.deinit();' (import std.core.regex), then 'if (re.find(s)) |m| … m[0] …', or 're.is_match(s)'"
    },
    .{
        .names = &.{ "re.compile", "regexp.MustCompile", "regexp.Compile", "Pattern.compile", "Regex.new" },
        .how = "'var re = try regex.compile(a, \"[0-9]+\"); defer re.deinit();' (import std.core.regex), then 'if (re.find(s)) |m| … m[0] …'"
    },
    .{
        .names = &.{ "re.findall", "re.finditer", "Regex.Matches" },
        .how = "'var re = try regex.compile(a, \"[0-9]+\"); defer re.deinit();' (import std.core.regex), then 'var at: usize = 0; while (re.find_at(s, at)) |m| { … m[0] …; at = m.end; }'"
    },
    .{
        .names = &.{ "re.sub", "re.split", "Regex.Replace", "Regex.Split" },
        .how = "'var re = try regex.compile(a, \"[0-9]+\"); defer re.deinit();' (import std.core.regex), then from one match to the next, 'while (re.find_at(s, at)) |m| { out.append_slice(s[at..m.start]); …; at = m.end; }'; plain text is 's.replace(a, old, new)', 's.split(sep)'"
    },
    .{
        .names = &.{
            "subprocess.run", "subprocess.Popen", "subprocess.check_output", "subprocess.call", "exec.Command",
            "Command.new", "Process.Start", "child_process.exec", "child_process.spawn"
        },
        .how = "'const out = try process.run(io.blocking(), a, .{ .argv = &.{ \"git\", \"status\" } });' runs it and takes what it prints, 'out.stdout', 'out.code' (import std.io, std.io.process)"
    },
    .{
        .names = &.{ "threading.Thread", "Thread.new", "Thread.start", "thread.Thread" },
        .how = "'var t = try thread.spawn(a, .{}, f, .{ 1 as u32 });', its result 't.join()' (import std.thread)"
    },
    .{
        .names = &.{ "threading.Lock", "threading.RLock" },
        .how = "'var m: sync.Mutex = .{};', held with 'var g = m.lock(); defer g.deinit();' (import std.thread.sync)"
    },
    .{
        .names = &.{
            "asyncio.run", "asyncio.gather", "asyncio.create_task", "asyncio.wait", "Promise.all", "Promise.allSettled",
            "Task.Run", "Task.WhenAll", "tokio.spawn", "tokio.join", "Executors.newFixedThreadPool",
            "Executors.newCachedThreadPool", "CompletableFuture.supplyAsync", "CompletableFuture.allOf"
        },
        .how = "several things at once go in an io.Group: 'var group = io.Group.init(my_io, a); defer group.deinit();', each one 'try group.spawn(|| => { … });', all of them waited for with 'try group.join();' (import std.io)"
    },
    .{
        .names = &.{ "Promise.race", "Task.WhenAny", "asyncio.wait_for" },
        .how = "the first that's done is 'io.select(my_io, a, &.{ … })', a limit on the time 'io.with_timeout(…)' (import std.io)"
    },
    .{
        .names = &.{ "Promise.resolve", "Promise.reject", "Task.FromResult" },
        .how = "nothing wraps a value that comes later: a function that waits just returns it, 'T' or '!T'"
    },
    .{
        .names = &.{ "asyncio.sleep", "Task.Delay", "tokio.time.sleep" },
        .how = "in a task 'try my_io.sleep(.from_ms(100));', with the io it was given; a thread of its own 'thread.sleep(.from_ms(100))' (import std.thread)"
    },
    .{
        .names = &.{ "Parallel.For", "Parallel.ForEach" },
        .how = "over many threads 'tasks.parallel_for(pool, n, .{}, |r| => { for i in [r.start..r.end) { … } });', the pool 'try tasks.Pool.init(a, .{})' (import std.thread.{tasks})"
    },
    .{
        .names = &.{ "time.Tick", "time.NewTicker", "time.NewTimer", "time.After", "time.AfterFunc" },
        .how = "a loop that waits: 'while (true) { try my_io.sleep(.from_secs(1)); … }'; a limit on something else 'io.with_timeout(…)' (import std.io)"
    },
    .{
        .names = &.{ "context.Background", "context.WithTimeout", "context.WithCancel", "context.WithDeadline" },
        .how = "what's started in an io.Group is stopped with 'group.cancel()', a limit on the time is 'io.with_timeout(…)' (import std.io)"
    },
    .{
        .names = &.{ "atomic.AddInt64", "atomic.AddInt32", "Interlocked.Increment", "Interlocked.Add" },
        .how = "'var n = Atomic(i64).init(0);', then 'n.fetch_add(1, .acq_rel)' (import std.core.atomic.{Atomic})"
    },
    .{
        .names = &.{ "fmt.Errorf", "errors.Wrap", "errors.New", "errors.Errorf" },
        .how = "an error is a name, 'return error.not_found;'; with words of its own 'return diag.fail(error.not_found, $\"no file {name}\");' (import std.diag)"
    },
    .{
        .names = &.{ "errors.Is", "errors.As" },
        .how = "errors compare by name: 'f() catch |e| { if (e == error.not_found) … }'"
    },
    .{
        .names = &.{ "traceback.print_exc", "traceback.format_exc" },
        .how = "what an error says is 'diag.why(e)' (import std.diag); one that comes out of main is printed with where it came from"
    },
    .{
        .names = &.{"functools.reduce"},
        .how = "'seq.items(xs).fold(0 as u32, |sum, x| => sum + x)' (import std.core.seq)"
    },
    .{
        .names = &.{ "functools.partial", "operator.itemgetter", "operator.attrgetter" },
        .how = "a small function is written where it's used: '|x| => x.name'"
    },
    .{
        .names = &.{"collections.defaultdict"},
        .how = "a value that's made when it's missing: 'm.get_or_put(a, k, 0).* += 1' on a 'HashMap(K, V)' (std.core.collections)"
    },
    .{
        .names = &.{ "collections.deque", "collections.OrderedDict", "collections.namedtuple" },
        .how = "taken from both ends it's 'Deque(T)', a map in the order things went in 'ArrayHashMap(K, V)' (std.core.collections); a named tuple is a struct"
    },
    .{
        .names = &.{
            "heapq.heappush", "heapq.heappop", "heapq.heapify", "heapq.nlargest", "heapq.nsmallest", "BinaryHeap.new"
        },
        .how = "'var q = PriorityQueue(T).init(); q.push(a, x);', the smallest first with 'q.pop()' (std.core.collections)"
    },
    .{
        .names = &.{ "VecDeque.new", "queue.Queue", "queue.PriorityQueue" },
        .how = "from both ends 'var d: Deque(T) = .{};' (std.core.collections); between threads 'thread.Channel(T)' (std.thread), between tasks 'io.Queue(T)' (std.io)"
    },
    .{
        .names = &.{ "copy.deepcopy", "copy.copy" },
        .how = "a struct is copied by assigning it; what it holds in memory of its own is copied by its 'clone(a)', a slice by 'xs.dupe(a)'"
    },
    .{
        .names = &.{ "struct.pack", "BitConverter.GetBytes", "binary.Write" },
        .how = "the bytes of a number are 'mem.bytes_of(u32, x, .little)', written one after another into a 'List(u8)' (import std.core.mem)"
    },
    .{
        .names = &.{ "struct.unpack", "BitConverter.ToInt32", "binary.Read" },
        .how = "a number is read from bytes with 'mem.read(u32, s[0..4], .little)' (import std.core.mem)"
    },
    .{
        .names = &.{
            "argparse.ArgumentParser", "flag.String", "flag.Int", "flag.Bool", "flag.Parse", "click.command",
            "getopt.getopt"
        },
        .how = "the options are a struct: 'const args = cli.parse(struct { size: usize = 1024, files: []const []const u8 });' (import std.io.process.cli)"
    },
    .{
        .names = &.{ "pathlib.Path", "Path.new", "PathBuf.from", "Path.of", "Paths.get", "PathBuf.new" },
        .how = "a path is text, '[]const u8': 'io.path.join(a, dir, name)', 'io.path.parent(p)', 'io.path.extension(p)' (import std.io)"
    },
    .{
        .names = &.{ "glob.glob", "filepath.Glob" },
        .how = "'io.walk_files(io.blocking(), a, dir, null)' gives the files, 'glob(\"*.txt\", path)' asks whether one fits (import std.core.text.{glob})"
    },
    .{
        .names = &.{
            "tempfile.mkdtemp", "tempfile.TemporaryDirectory", "tempfile.NamedTemporaryFile", "os.MkdirTemp",
            "os.CreateTemp", "Path.GetTempFileName"
        },
        .how = "'var tmp = try io.TempDir.create(a, \"name\"); defer tmp.deinit();', a file in it 'tmp.file(a, \"x\")' (import std.io)"
    },
    .{
        .names = &.{ "File.ReadAllLines", "File.ReadLines", "Files.readAllLines", "Files.lines" },
        .how = "read it and walk the lines: 'const s = try io.read_file(io.blocking(), a, path); for line in s.lines() { … }' (import std.io)"
    },
    .{
        .names = &.{
            "urllib.request.urlopen", "requests.get", "requests.post", "http.Get", "axios.get", "axios.post",
            "WebClient.DownloadString"
        },
        .how = "requests go through a client, 'const c = http.Client{ .io = io.blocking(), .a = a };': 'try c.get(url, 1 << 20)' gives the body (import std.http, std.io)"
    },
    .{
        .names = &.{ "http.HandleFunc", "http.ListenAndServe", "http.createServer", "Flask" },
        .how = "'try http.serve(.{ .port = 8080, .stop = .asked }, |r| => { if (r.matches(.get, \"/\")) |_| return r.respond_text(200, \"hi\"); … });' (import std.http)"
    },
    .{
        .names = &.{ "socket.socket", "TcpStream.connect", "net.Dial", "Socket.new" },
        .how = "'var c = try io.connect(io.blocking(), \"example.com\", 80);' (import std.io)"
    },
    .{
        .names = &.{ "TcpListener.bind", "net.Listen" },
        .how = "'try io.serve(.{ .port = 7000, .stop = .asked }, |c: *io.Connection| => { … });' (import std.io)"
    },
    .{
        .names = &.{ "zipfile.ZipFile", "zip.NewReader", "zip.OpenReader", "ZipFile.OpenRead" },
        .how = "'try zip.read(a, data)' gives the entries of the bytes of a zip file, 'zip.write(a, entries)' makes one (import std.compress.zip)"
    },
    .{
        .names = &.{"textwrap.dedent"},
        .how = "text over several lines is written with '\\\\' in front of each, and what's before the '\\\\' isn't part of it"
    },
    .{
        .names = &.{ "sqlite3.connect", "sql.Open" },
        .how = "no database comes with the library: the drivers are packages of their own"
    },
    .{
        .names = &.{ "runtime.GC", "System.gc", "GC.Collect", "gc.collect", "Runtime.getRuntime" },
        .how = "there's no garbage collector: what was made is released with 'defer x.deinit();', or all of it at once with a 'mem.Arena' (std.core.mem)"
    },
    .{
        .names = &.{ "Object.assign", "Object.freeze" },
        .how = "a struct is copied by assigning it, 'var y = x; y.size = 2;'; what mustn't change is a 'const'"
    },
    .{
        .names = &.{ "Reflect.ownKeys", "reflect.ValueOf" },
        .how = "the fields of a type are '#fields(T)': 'for f in #fields(T) { … f.name … #field(x, f.name) … }'"
    },
    .{
        .names = &.{"Enum.GetValues"},
        .how = "'for v in enum_values(E) { … }' (import std.core.collections.{enum_values})"
    },
    .{
        .names = &.{ "Buffer.from", "Buffer.alloc", "Encoding.UTF8.GetBytes", "Encoding.UTF8.GetString" },
        .how = "text is its bytes already, a '[]const u8'; room for some is 'mem.alloc(a, u8, n)' (import std.core.mem), one that grows a 'List(u8)'"
    },
    .{
        .names = &.{ "Buffer.BlockCopy", "System.arraycopy", "Array.Copy" },
        .how = "'mem.copy(dst[0..n], src[i..i + n])' (import std.core.mem)"
    },
    .{
        .names = &.{ "String.new", "String.from", "string.Builder" },
        .how = "text that stays as it is is a '[]const u8' (\"abc\" is one; a copy 's.dupe(a)'), text that grows a 'List(u8)': 'out.print($\"{x}\")'"
    },
    .{
        .names = &.{ "String.fromCharCode", "String.fromCodePoint", "Character.toString" },
        .how = "a character goes into a string with 'c': '$\"{x:c}\"'"
    },
    .{
        .names = &.{ "String.format", "String.Format", "string.Format" },
        .how = "text with values in it is 'fmt.alloc_print(a, $\"…{x}…\")' (import std.core.fmt)"
    },
    .{
        .names = &.{"template.New"},
        .how = "text with values in it is a '$\"…{x}…\"' string, over several lines with '$\\\\' in front of each"
    },
    .{
        .names = &.{ "Integer.compare", "Double.compare", "Long.compare", "String.Compare" },
        .how = "compare with '<' and '=='; a sort asks which goes first: 'xs.sort_by(|x, y| => x.size < y.size)'"
    },
    .{
        .names = &.{"Objects.requireNonNull"},
        .how = "a '*T' is never null; a '?T' is taken apart with 'x ?? …' or 'if (x) |v|'"
    },
    .{
        .names = &.{ "Arrays.asList", "Array.of" },
        .how = "some values in a row are '&.{ 1, 2, 3 }' where a slice is wanted, 'const xs = [_]u32{ 1, 2, 3 };' by themselves"
    },
    .{
        .names = &.{ "Collections.emptyList", "Array.Empty" },
        .how = "an empty slice is '&.{}'"
    },
    .{
        .names = &.{ "Collectors.toList", "Collectors.groupingBy", "Collectors.toSet" },
        .how = "a chain ends with '.to_slice(a)', '.to_list(a)', '.to_set(a)', '.group_by(a, |x| => x.kind)'"
    },
    .{
        .names = &.{"Enumerable.Range"},
        .how = "'seq.range(1, 11)' is 1 … 10 (import std.core.seq); a loop alone is 'for i in [1..11)'"
    },
    .{
        .names = &.{ "math.factorial", "math.comb", "math.perm" },
        .how = "multiply them: 'seq.range(1 as u64, n + 1).product()' (import std.core.seq)"
    },
    .{
        .names = &.{ "RefCell.new", "Cell.new" },
        .how = "what a '*T' points to is changed as it is, 'p.count += 1': nothing to wrap it in"
    },
    .{
        .names = &.{"Default.default"},
        .how = "'.{}' is a struct with all its defaults"
    },
    .{
        .names = &.{
            "fmt.Scanln", "fmt.Scan", "bufio.NewScanner", "bufio.NewReader", "Console.ReadLine", "Scanner.new"
        },
        .how = "lines come from 'var lines = io.BufferedReader.init(io.stdin(), &buf); while (try lines.take_line()) |line| { … }' (import std.io); one question 'try terminal.ask(a, \"name: \")' (std.io.terminal)"
    },
    .{
        .names = &.{ "fmt.Sscanf", "fmt.Sscan" },
        .how = "'if (fmt.scan(\"{i32}x{i32}\", s)) |got| … got.0 …' (import std.core.fmt)"
    },
    .{
        .names = &.{"bufio.NewWriter"},
        .how = "'var w = io.BufferedWriter.init(inner, &buf);', at the end 'try w.flush();' (import std.io)"
    },
    .{
        .names = &.{ "io.Copy", "io.WriteString" },
        .how = "'try w.write(s)' writes some text, 'try io.copy(w, r)' all a reader gives"
    },
    .{
        .names = &.{ "json.NewDecoder", "json.NewEncoder", "json.dump" },
        .how = "text is read into a type with 'try json.parse(T, a, text)', a value written to a writer with 'try json.write(w, x)' (import std.core.json)"
    },
    .{
        .names = &.{ "log.Fatal", "log.Fatalf", "log.Panic" },
        .how = "'log.err($\"…\")' (import std.diag.log), then 'process.exit(1)'; most often an error goes up by itself, 'return error.bad_input;'"
    },
    .{
        .names = &.{ "Debug.Assert", "assert.Equal" },
        .how = "'if (!cond) #panic(\"…\")'; in a test 'try #expect(cond)'"
    },
};
// 后面不带括号的：sys.argv、Math.PI
const values = [_]Said{
    .{
        .names = &.{ "sys.argv", "os.Args", "process.argv" },
        .how = "the words after the program are 'try process.args(a)', options put in a struct 'cli.parse(struct { … })' (import std.io.process)"
    },
    .{
        .names = &.{ "os.environ", "process.env" },
        .how = "one variable is 'try process.env_var(a, \"HOME\")', null when it isn't set, all of them 'process.environ(a)' (import std.io.process)"
    },
    .{
        .names = &.{ "sys.stdin", "os.Stdin", "process.stdin", "System.in", "Console.In" },
        .how = "it's 'io.stdin()', a reader (import std.io)"
    },
    .{
        .names = &.{ "sys.stdout", "os.Stdout", "process.stdout", "Console.Out", "std.cout" },
        .how = "it's 'io.stdout()', a writer; a line is printed with 'io.println($\"{x}\")' (import std.io)"
    },
    .{
        .names = &.{ "sys.stderr", "os.Stderr", "process.stderr", "Console.Error" },
        .how = "it's 'io.stderr()', a writer; a line is printed there with 'io.eprintln($\"{x}\")' (import std.io)"
    },
    .{
        .names = &.{ "sys.platform", "process.platform", "runtime.GOOS", "os.name", "Environment.OSVersion" },
        .how = "which system it's built for is known while compiling: 'if (builtin.os == .windows) …' (import builtin)"
    },
    .{
        .names = &.{ "Math.PI", "M_PI" },
        .how = "it's 'math.pi' (import std.core.math)"
    },
    .{
        .names = &.{"Math.E"},
        .how = "it's 'math.e' (import std.core.math)"
    },
    .{
        .names = &.{
            "Number.MAX_SAFE_INTEGER", "Integer.MAX_VALUE", "Long.MAX_VALUE", "Int32.MaxValue", "int.MaxValue"
        },
        .how = "it's 'num.max_of(i32)' (import std.core.num)"
    },
    .{
        .names = &.{ "Number.MIN_SAFE_INTEGER", "Integer.MIN_VALUE", "Int32.MinValue", "int.MinValue" },
        .how = "it's 'num.min_of(i32)' (import std.core.num)"
    },
    .{
        .names = &.{ "Number.EPSILON", "f64.EPSILON", "f32.EPSILON" },
        .how = "it's 'num.epsilon(f64)' (import std.core.num)"
    },
    .{
        .names = &.{ "Environment.NewLine", "os.linesep", "os.EOL" },
        .how = "a line ends with \"\\n\", on every system"
    },
    .{
        .names = &.{"Environment.CurrentDirectory"},
        .how = "it's 'try process.cwd(a)' (import std.io.process)"
    },
    .{
        .names = &.{"Environment.ProcessorCount"},
        .how = "it's 'thread.cpu_count()' (import std.thread)"
    },
    .{
        .names = &.{"Environment.TickCount"},
        .how = "it's 'time.Instant.now()', how long since then 't.elapsed()' (import std.core.time)"
    },
    .{
        .names = &.{"DateTime.Now"},
        .how = "it's 'DateTime.now_local()' (import std.core.time.{DateTime})"
    },
    .{
        .names = &.{"DateTime.UtcNow"},
        .how = "it's 'DateTime.now_utc()' (import std.core.time.{DateTime})"
    },
    .{
        .names = &.{ "String.Empty", "string.Empty" },
        .how = "it's \"\""
    },
    .{
        .names = &.{"Random.Shared"},
        .how = "'rng.range(i32, 1, 7)', rng a generator you hold: 'var rng = random.Random.init(io.random_seed());' (import std.core.random, std.io)"
    },
    .{
        .names = &.{ "string.ascii_lowercase", "string.ascii_letters", "string.digits", "string.punctuation" },
        .how = "ask one byte at a time: 'ascii.is_lower(c)', 'ascii.is_alpha(c)', 'ascii.is_digit(c)' (import std.core.text.{ascii})"
    },
    .{
        .names = &.{ "strings.Builder", "bytes.Buffer" },
        .how = "text that grows is a 'List(u8)': 'var out = List(u8).init(a); out.print($\"{x}\"); out.items' (std.core.collections)"
    },
    .{
        .names = &.{"sync.WaitGroup"},
        .how = "several things at once go in an io.Group: 'var group = io.Group.init(my_io, a); defer group.deinit();', each one 'try group.spawn(|| => { … });', all of them waited for with 'try group.join();' (import std.io)"
    },
    .{
        .names = &.{"sync.Once"},
        .how = "'var ready: sync.Once = .{};', then 'ready.call(f)' (import std.thread.sync)"
    },
    .{
        .names = &.{ "http.StatusOK", "http.StatusNotFound", "HttpStatusCode.OK" },
        .how = "a status is its number: 200, 404"
    },
    .{
        .names = &.{"io.EOF"},
        .how = "the end isn't an error: 'read' gives 0 bytes there, 'take_line' null"
    },
    .{
        .names = &.{"module.exports"},
        .how = "what other files may use is marked 'pub'"
    },
    .{
        .names = &.{ "binary.LittleEndian", "binary.BigEndian", "base64.StdEncoding" },
        .how = "the order of the bytes is an argument: 'mem.read(u32, s[0..4], .little)', 'mem.bytes_of(u32, x, .big)' (import std.core.mem)"
    },
    .{
        .names = &.{ "Encoding.UTF8", "Encoding.ASCII", "StandardCharsets.UTF_8" },
        .how = "text is UTF-8 bytes already, a '[]const u8'; other encodings are in std.core.text.charset"
    },
};

/// 整条路径（sys.argv、Math.PI、os.environ）在这里怎么写；没登记的是 null
pub fn library_value(path: []const u8) ?[]const u8 {
    for *way in &values { if (way.names.contains(path)) return way.how; }
    return null;
}

/// 源码里从 at 这个名字起、点连着的整条路径（sys.argv、Environment.NewLine）
pub fn path_at(c: *Checker, at: Span) []const u8 {
    const text = c.span_text(.{ .unit = at.unit, .begin = at.begin, .end = at.end + 80 });
    var end = (at.end - at.begin) as usize;
    while (end + 1 < text.len and text[end] == '.' and ascii.is_ident_start(text[end + 1])) {
        end += 1;
        while (end < text.len and ascii.is_ident(text[end])) end += 1;
    }
    return text[0..end];
}

/// 有人拿整条路径搜（basalt search os.getcwd）：这里怎么写，没登记的是 null
pub fn library_known(a: mem.Allocator, path: []const u8) ?[]const u8 {
    for *way in &calls {
        if (!way.names.contains(path)) continue;
        return fmt.alloc_print(a, $"'{plain(a, way.ours)}'{if (way.from.len == 0) "" else $" (import {way.from})"}");
    }
    for *way in &said { if (way.names.contains(path)) return way.how; }
    return library_value(path);
}

/// 这个调用是不是上面的一条：报了是 true。被调的不认识（或者那个模块里没有）时问
pub fn library_call(b: *Body, n: *ast.Node, c: ast.Call) bool {
    const path = n_text(b, c.callee.span);
    for *way in &calls {
        if (!way.names.contains(path)) continue;
        const at = b.at(n.span);
        const tried = b.x.c.span_text(.{ .unit = at.unit, .begin = at.begin -| 4, .end = at.begin }) == "try ";
        var ours = if (tried) way.ours.strip_prefix("try ") ?? way.ours else way.ours;
        var needs = way.from;
        // path.dirname(p)，path 就是 import std.io.path 来的：用手上这个名字
        if (c.callee.data is .field f) if (module_named(b.ctx(), f.base)) |m| if (ours.starts_with("io.path.")) {
            if (m.unit < b.x.c.w.mods.len and b.x.c.w.mods[m.unit].src().prefix == "std.io.path") {
                ours = fmt.alloc_print(b.al(), $"{n_text(b, f.base.span)}{ours[7..]}");
                needs = "";
            }
        };
        const text = if (way.from == "std.thread") slept(b, path, c.args) else filled(b, ours, c.args);
        const from = if (needs.len == 0) "" else fmt.alloc_print(b.al(), $" (import {needs})");
        rep(b, "S001", c.callee.span, $"unknown function '{path}': write '{text ?? plain(b.al(), ours)}'{from}");
        // 写死了例子的（睡多久、按什么排、解成什么类型）只说，不替人改
        const whole = text != null
            and !way.ours.contains("x.name")
            and !way.ours.contains("(T,");
        if (whole) fix(b, fmt.alloc_print(b.al(), $"write '{text}'"), n.span, text);
        return true;
    }
    for *way in &said {
        if (!way.names.contains(path)) continue;
        rep(b, "S001", c.callee.span, $"unknown function '{path}': {way.how}");
        return true;
    }
    return false;
}

// 睡多久：Go 的 time.Sleep(3 * time.Millisecond)、Java 的 Thread.sleep(100)（毫秒）、Python 的 time.sleep(0.5)（秒）。
// 数是写出来的才换得准，算出来的是 null
fn slept(b: *Body, path: []const u8, args: []const *ast.Node) ?[]const u8 {
    if (args.len != 1) return null;
    const text = n_text(b, args[0].span);
    if (path == "Thread.sleep" or path == "time.sleep") {
        if (fmt.parse_int(u64, text, 10) catch null) |n|
            return fmt.alloc_print(
                b.al(), $"thread.sleep(.{if (path == "Thread.sleep") "from_ms" else "from_secs"}({n}))"
            );
        const secs = (fmt.parse_float(f64, text) catch null) ?? return null;
        return if (path == "time.sleep") fmt.alloc_print(b.al(), $"thread.sleep(.from_ms({(secs * 1000) as u64}))")
            else null;
    }
    const cut = text.split_once(" * ");
    var count = if (cut) |x| x.head else "1";
    var unit = if (cut) |x| x.tail else text;
    if (count.starts_with("time.")) { const old = count; count = unit; unit = old; } // time.Second * 2
    const n = (fmt.parse_int(u64, count, 10) catch null) ?? return null;
    return switch (unit) {
        "time.Millisecond" => fmt.alloc_print(b.al(), $"thread.sleep(.from_ms({n}))"),
        "time.Second" => fmt.alloc_print(b.al(), $"thread.sleep(.from_secs({n}))"),
        "time.Minute" => fmt.alloc_print(b.al(), $"thread.sleep(.from_secs({n * 60}))"),
        "time.Microsecond" => fmt.alloc_print(b.al(), $"thread.sleep(.from_ns({n * 1000}))"),
        "time.Nanosecond" => fmt.alloc_print(b.al(), $"thread.sleep(.from_ns({n}))"),
        else => null
    };
}

// 实参填进去；不够的是 null
fn filled(b: *Body, ours: []const u8, args: []const *ast.Node) ?[]const u8 {
    var out = List(u8).init(b.al());
    var i: usize = 0;
    while (i < ours.len) : (i += 1) {
        const next = if (i + 1 < ours.len) ours[i + 1] else 0;
        if (ours[i] != '$' or !(next == 'a' or ascii.is_digit(next))) {
            out.push(ours[i]);
            continue;
        }
        i += 1;
        if (next == 'a') {
            const alloc = mem_allocator(b.x.c.w);
            out.append_slice((if (alloc) |t| visible_allocator(b, t) else null) ?? "a");
        } else {
            const k = (next - '0') as usize;
            if (k >= args.len) return null;
            out.append_slice(n_text(b, args[k].span));
        }
    }
    return out.items;
}

// 实参不够：照样子写，x、y、z
fn plain(al: mem.Allocator, ours: []const u8) []const u8 {
    return ours.replace(al, "$0", "x").replace(al, "$1", "y").replace(al, "$2", "z").replace(al, "$a", "a");
}

test "别的语言的标准库的表：一条路径只写一处" {
    for *w, i in &calls, [0..) {
        for name in w.names {
            for *other in calls[i + 1 ..] { try #expect(!other.names.contains(name)); }
            for *other in &said { try #expect(!other.names.contains(name)); }
        }
    }
    for *w, i in &said, [0..) {
        for name in w.names { for *other in said[i + 1 ..] { try #expect(!other.names.contains(name)); } }
    }
}
