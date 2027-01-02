# 模块、包、测试和构建

写法见 [syntax.md](syntax.md)（第 1 节模块、第 17 节 C 互通、第 18 节测试、第 20 节热重载），常驻进程和直接出 IR 见 [daemon.md](daemon.md)、[llvm.md](llvm.md)。
（本篇是生成 C 那版写的，里面"生成的 `.h` / `.c`""调 clang 编"这类说法按新路线理解成"一个模块一个 LLVM 模块""进程内出目标文件"；做到哪改哪。）
这一篇讲规则：import 怎么找名字、包怎么描述和下载、测试怎么跑、构建怎么编和缓存、工具链里有什么。用户 2026-12-09 定了"能简单就简单"，
第 6 节列了明确不做的。

## 1. 模块和 import

一个 `.bsl` 文件是一个模块，生成一对 `.h` / `.c`。

```zig
import std.core.mem;                     // 名字是最后一段：mem.copy(…)
import std.core.{List, HashMap};         // 带进具体的名字
import std.core.mem.{copy, eql};         // 模块里的具体函数
import std.core.fmt as f;                // 起别名
import std.core.mem.{copy as copy_bytes, eql};   // 列表里的某一个起别名：只在这个文件里叫这个名字
import std.core.*;                       // 带进 std/core/index.bsl 导出的全部（用到才解析）
import .lexer;                      // 这个文件所在的文件夹里的 lexer.bsl
import ..util.text;                 // 往上一层（最多一层；再远的写包的全名：import app.util.text;）
import engine.render.{Mesh};        // 依赖的包
pub import .os.{Handle, open};      // 转出：别的模块 import 这个模块时也看得见
pub import .shapes.*;               // 转出 shapes 导出的全部
```

- 用户 2026-12-10 讨论过改成命名空间（路径用 `::`、文件开头声明属于哪个命名空间、`import std::io` 只带进短名字），最后定**保留这一套**：
  `import std.core.io.{a, b, c}`、`import std.core.io.*`；`index.bsl` 安排整个文件夹的导入导出、把下层的转发上来——`List`、`HashMap` 这类常用的类型建议转发到比较高的层级，
  `import std.core.{List, HashMap};` 就能用。
- **哪些不用手写 import**（用户 2026-12-09 定，取代"同文件夹 `index.bsl` 导出的免写"）：
  1. **同一个文件夹里，别的文件 `pub` 的声明直接用名字**（`render/draw.bsl` 里直接写 `Mesh`，它是 `render/mesh.bsl` 的 `pub const Mesh`）；`index.bsl` 也是这个文件夹的一个文件；
  2. **`index.bsl` 里写的自动导入**：和导出是两部分——`pub …` / `pub import …` 是**导出**（别的文件夹、别的包看得见的）；`auto import …;` 是**这个文件夹的自动导入**
     （这个文件夹的每个文件不写 import 就有这些名字，写法同 `import`：`auto import std.io;`、`auto import std.core.{List, HashMap};`；`auto import` 这个写法是自己定的）；
  3. **父目录的自动导入对子文件夹也生效**：一个文件能用的自动导入 = 它所在文件夹往上一直到包根，每一层 `index.bsl` 的 `auto import`；
  4. 别的都要写 import：子文件夹里的、父目录里的普通文件、别的包。编辑器补全时自动加 import。
  - 冲突：近的盖远的——这个文件自己的声明、import、局部变量 > 同文件夹别的文件的 `pub` > 本文件夹的 `auto import` > 父目录的 `auto import`；
    同一层里两处给了同一个名字（两个兄弟文件都 `pub` 了 `Mesh`、两条 `auto import` 绑了同一个名字）用到时报错，提示写 `import .mesh.{Mesh};` 选一个；
    两个模块里要用的名字一样、或者和自己的声明撞了：列表里给其中一个起别名（`import .geo.{dot as geo_dot};`，2026-12-23 自己定的，同 TypeScript 的 `import { a as b }`；
    只在这个文件里换名字，`pub import` 转出去的也是别名；运算符不能改名）。
    文件改名（2026-12-24）：模块的名字就是文件的名字，所以改的是文件——语言服务认 `workspace/willRenameFiles`（编辑器里给 .bsl 文件改名时先来问），
    别的文件里 import 它的那一段、经模块名用到它的地方（`lib.twice`）跟着换（`queries.file_rename_edits`；经别名用的只换 import 里那一段，
    标准库和下载的包不动；只管还在原来的文件夹里的）。
  - 只在包里（有 `package.jsonc` 的目录往下）生效：散文件的隐式包只有它自己，同目录的别的 `.bsl` 不算兄弟；
  - 代价：要知道兄弟文件 `pub` 了什么，同文件夹的文件都要解析（只解析、不检查没用到的）；
  - C 里：用到了才 `#include` 那个模块的头文件，名字照常带前缀，生成的 C 和写了 import 一样。
- 只能写在文件顶层；包里的文件出不了包的目录（`..` 到包根为止）。
- 路径里文件夹后面的最后一段：先找它里面的文件（大小写要对上）、子文件夹，都不是就是文件夹 `index.bsl` 里的声明（`import .collections.{List}`，自己定的）。
  `index.bsl` 转出兄弟文件的声明（`pub import .list.{List};`）和那个文件自己的 `pub` 算同一个，不报歧义。
- 名字查找的顺序：局部变量 → 这个文件的声明和 import 的名字 → 同文件夹别的文件 `pub` 的 → 本文件夹和往上各层 `index.bsl` 的 `auto import`（近的先）→ `import 路径.*` 带进来的 → 包名（基本类型 `i32`、`bool`……是保留的名字，不能重新声明）。两个 `.*` 都有的名字用到时报错。
- `pub import .x.*`：x 导出的全部也由这个模块转出（自己的声明和具名的 `pub import` 优先；几个 `pub import .*` 都有、又不是同一个声明的名字用到时报歧义）。
  自己定的：包的根、std 的根这种对外的接口建议列名字（`std/core/index.bsl` 的 `pub import .collections.{List, HashMap, …}`）：`collections` 还导出 `Entry`、`MapIter`、`Handle`、`Slot` 这些配套的类型，
  全转出到根上会把短名字占掉（以后 `os`、`fs` 也有 `Handle` 时 `import std.core.*` 就歧义了）；配套的类型留在 `std.core.collections` 里。
- 没用到的 import 是警告（S102；`pub import` 转出的（包括 `pub import .x.*`）、`auto import` 不报，它们是给别的文件用的；文件里有错时不报）。
- 自己定的实现细节：`auto import` 写在别的文件里、写成 `pub auto import` 都是错误 S023；`..` 只往上一层（更远的用包名开头从包根找：`import app.util.text;`）；
  包名自己就是包的 `index.bsl`（`import app;`、`import app.{Config};`、`import app.Config;`，2026-12-28），和别的包看见的一样——子文件夹里要用包对外的那几个类型时不用写 `app.index`；
  包里读进来的模块要解析它同文件夹的全部文件和往上各层的 `index.bsl`，现在读进来的都检查（按用到的查跟常驻进程的增量检查）。
- 包内的模块可以互相 import；包之间单向依赖，有环报错。
- std 也照这个规矩：别的包（你的程序）只看得见各个 std 包的 `index.bsl` 导出的，`import std.core.time` 的 `time` 就是 `std/core/index.bsl` 里 `pub import .math.time;` 转出的。
  文件按用途放在文件夹里（`collections/` 里有 seq / sort，`text/` 里有 regex，`fmt/` 里有 json，`math/` 里有 time / simd；2026-12-11 用户要收纳文件夹，分法自己定的），转出的名字是最后一段：
  挪文件不改对外的路径；std 的包自己里面按文件找（`std/core` 里写 `import std.core.math.time`）。
- std 在哪（自己定的）：环境变量 `BASALT_STD` 指向 `std.core` 的文件夹；不然从编译器的可执行文件往上找有 `std/core/index.bsl` 的那层（装好的工具链是它根下的 `std/`，开发时是仓库的 `std/`）。
  `std/` 下一个子目录一个包：底下几层 `std.core`、`std.sys`、`std.heap`、`std.thread`、`std.io`、`std.diag`、`std.hooks`（std.md 第 0.3 节），上面 `std.http`、`std.tls` 这些官方库
  （用户 2026-12-11 定：std 是一个命名空间，核心包叫 `std.core`，别的官方库是 `std.` 开头的包；2026-12-14 定拆包）。
  **用户的包 `import std.xxx` 不写 `deps` 也认**（工具链里 `std/xxx` 那个包，用到时才读；自己定的，同 Rust 的 `std`、Go 的标准库不用写依赖）；
  std 自己的包只能往下依赖，用到的 std 包写在 `deps` 里（路径依赖，依赖图查得出环；种子也认得）。别的包用 std 时它里面的警告不报、不能改名（同下载的包）；
  根包就是它时（在编辑器里改 std 的文件、`basalt doc std/core`）它的警告照报、能改名。版本：`std.core` 和工具链同一个版本号、跟着工具链走；
  别的 `std.` 包各有各的版本号（用户 2026-12-11 定），要别的版本时照普通的依赖写进 `deps`。包名可以是几段名字用 `.` 连起来（import 时按段比），`std.` 开头的留给官方。
- **按目标挑的实现**（用户 2026-12-14 要“编译器按目标链不同的实现”，做法自己定的，同 Go 的 `_windows.go` / `_amd64.go`）：
  同一个模块按目标写几份，文件名带标签——`名字.windows.bsl`、`名字.linux.bsl`、`名字.macos.bsl`、`名字.posix.bsl`（Linux / macOS / 安卓）、
  `名字.x86_64.bsl`、`名字.aarch64.bsl`（架构，同 `platform.Arch` 的名字）、`名字.linux-aarch64.bsl`（系统加架构）；不带标签的 `名字.bsl` 是别的目标都用的。
  装模块时按 `--target=` 只读最贴切的那份（系统加架构 > 系统、架构 > posix > 不带标签的；两份一样贴切是错 B006），`import .名字`、同文件夹的兄弟都当它是 `名字.bsl`，
  模块名、符号名里不带标签（调用栈里还是 `std.io.evented`）；对不上目标的变体不解析、不检查、不生成。
  公共的逻辑写在一个文件里、按目标不同的那几个函数放进带标签的文件（同文件夹 `pub` 的直接看得见），比在每个函数里 `if (builtin.os == …)` 清楚，
  加一个系统、架构只是多一份文件。**几份是一个接口**：读进来的那份和别的变体的 `pub` 声明（名字、种类、签名的写法）要一样，不一样报 B006——
  在哪个平台上编都能发现别的平台少实现了什么（别的变体只解析）。LSP 打开某个变体时按它的标签定目标（`evented.linux.bsl` 在 Windows 上也按 Linux 查）；
  直接编一个对不上目标的变体是错（B006）。
  文件夹名本身是标签的（`std/crt/linux/`：系统调用写的小 C 库）整个只属于那个目标：测试、列包里的文件时别的目标上不进去（自己定的，2026-12-17：Windows 上测 std.crt 读了 `linux/`，它的 `memcpy` 和 `crt.windows.bsl` 的重复）。
  只属于一个平台、给那个平台的几份实现共用的（Windows API 的声明、`finish_windows` 这种），放进只有那一份的模块（`win32.windows.bsl`）：
  一份的组不做接口检查，别的平台上这个模块不存在——不让平台私有的东西混进几份共同的接口（自己定的）。
- `builtin` 是编译器给的模块（`import builtin;`），都是编译期常量（`if (builtin.mode == .debug)` 只留走得到的那支，syntax.md 第 16 节）：
  `builtin.os`（`.windows` / `.linux` / `.macos` / `.android`）、`builtin.arch`（字符串：`"x86_64"`、`"aarch64"`、`"riscv64"`、`"loongarch64"`、`"powerpc64le"`、`"s390x"`）、
  `builtin.libc`（目标 C 库名，`"glibc"`、`"musl"`、`"ucrt"`、`"libSystem"`、`"bionic"`，裸机和 GPU 为 `"none"`）、`builtin.endian`（`"little"` / `"big"`；按字节读写整数用 `mem.le` / `mem.be` 换成本机的）、`builtin.mode`（`.debug` / `.release`）、`builtin.is_test`、`builtin.sanitize`、`builtin.profile`、`builtin.hot`（`basalt run --hot` 编的）、`builtin.counters`（编进了 LLVM 的计数：`--coverage`、`--pgo-gen`）。

### 1.1 符号和目标文件

（2026-12-09 起直接出 LLVM IR，不经 C；以前这里写的是生成 C 那版的规矩。）

| basalt | 目标文件里 |
|---|---|
| 不写 `pub`、别的模块没用到的 | 本地符号（`internal`），优化器能内联、删掉 |
| 别的模块用到的 | `包名.模块.名字`（`engine.render.Mesh.draw`），外部链接、藏在产物里（`hidden`） |
| `export fn`、`@export("名字")` | 就是写的那个名字，走 C 的调用约定；编成库时露出去，头文件见 4.7 |

- **名字前缀**：包名 + 模块的路径（`std/core/mem` 的 `copy` 是 `std.core.mem.copy`）；包的根模块只用包名。`package.jsonc` 里能设短前缀：`"prefix": "eng"`。
- 一个模块一个目标文件。泛型的实例归到类型参数所在的模块，只生成用到的。
- 生成时一个函数、一个全局变量一个段（LLVM 的 `FunctionSections` / `DataSections`，同 clang 的 `-ffunction-sections -fdata-sections`），链接加 `--gc-sections` 删掉没用到的：
  依赖包（std 也是）里的 `export fn` 只在它的模块有人要（import 到的、装模块时点名读的：测试 / 基准的运行器、钩子）时才当根生成，同文件夹的兄弟顺带读进来的不算（自己定的，2026-12-12：不然 `std.core.diag` 的运行器会编进每个程序）。
  import 了整个 std 也只链用到的（`import std.core.io` 的 hello world，Windows：debug 档 335 KB → 22.5 KB，release 档 44.5 KB → 22 KB；2026-12-11 量）。热重载编的不删（补丁以后可能用到任何一个）；插桩的（覆盖率、消毒器、模糊测试）也不删：覆盖率的映射这些段没有别处引用，会被当成没用到的删掉。
  按需检查（用户 2026-12-11 定）：根包的函数都查、都生成；依赖包（std 和别的包）里声明的只定签名，从根包走得到的才查体、才生成
  （`front/sema/reach.bsl`：每查完一个要生成的体就走一遍它引用的函数；泛型本来就只生成用到的实例）。没用到的依赖包函数里的错不报——
  std 自己的完整性由 std 当根包时的检查和用例保证。每个模块一个目标文件、按内容缓存（每个项目一份）：同一个 hello world 再编一次 1.2 s → 0.97 s，
  剩下的大头是链接（约 0.4 s，含 PDB）和读、解析（约 0.3 s）。
- C 头文件当模块：`package.jsonc` 的 `"c"` 的 `"modules"` 起名，`import sqlite;` 照样写（syntax.md 第 17 节）。

## 2. 包

有 `package.jsonc` 的目录是一个包：可见性、发布、编译参数的单位。

`basalt init [文件夹] [--lib] [--name=名字]`（2026-12-25，自己定的，同 `cargo init`）新建一个：`package.jsonc`、`main.bsl`（库是 `index.bsl`）带一条测试、`.gitignore`；
已经有的文件不动，已经是包的不做；名字默认从文件夹的名字来，改成代码里能用的写法。`run` / `build` / `debug` 不写文件时用当前文件夹的 `main.bsl`。

```jsonc
{
  "name": "game",
  "prefix": "game",                                 // 可选：生成的 C 名字的前缀，默认就是 name
  "deps": {
    "engine": { "path": "../engine" },              // 本地的包
    "json":   { "url": "https://github.com/someone/json/releases/download/v1.2.0/json.tar.gz", "hash": "…" },
    "mcp":    { "url": "https://github.com/someone/mono/archive/v2.0.tar.gz", "hash": "…", "dir": "packages/mcp" }  // monorepo 里的一个包
  },
  "overrides": {                                    // 依赖的依赖里所有 json 都用这一个
    "json": { "url": "https://github.com/someone/json/releases/download/v1.3.0/json.tar.gz", "hash": "…" }
  },
  "optimize": { "engine": "O2" },                   // 可选：开发档里这几个包也按 O2 编（第 4.2 节）；"*" 是全部依赖，"std" 是标准库
  "c": {                                            // C / C++ 的部分，见 syntax.md 第 17.1 节
    "sources": ["vendor/sqlite3.c"],
    "modules": { "sqlite": { "headers": ["sqlite3.h"], "strip_prefix": ["sqlite3_", "SQLITE_"] } },
    "libs": ["z"], "lib_dirs": ["vendor/lib"],      // 链接的库（-l）和找它们的目录（-L，相对包的目录；第十三批加的 lib_dirs）
    "on": { "windows": { "libs": ["gdi32"] } },     // 只给某个平台的 sources / include / defines / libs / lib_dirs，接在上面的后面；名字同文件名里的标签（windows、posix、linux-aarch64……）
    "optimize": "O2",                               // 开发档里自己的 C 也按 O2 编（包着一个大库、没人单步进去的）
    "libc": true,                                   // 直接用系统的 C 库（调它的函数、f80 / f128 的数学函数）：链它，不走 std.crt
    "dlopen": true                                  // 运行时载动态库（std.sys.Library）：Linux 的动态加载器在 C 库里，那里链 C 库；Windows 不受影响
  }
}
```

- **外部包**（用户 2026-12-07 定）：没有官方仓库，依赖写 GitHub release 产物的链接 + 哈希，链接 + 哈希就是钉死的版本，不做版本求解、不要锁文件（同 Zig 的 `build.zig.zon`）。
  - `basalt add github.com/owner/name`（2026-12-31，自己定的）：给仓库的网址就问 GitHub 该用哪一版——最新 release 里打好的 `.tar.gz`、没有就它的源码包，
    没有 release 的用版本号最大的标签，标签也没有的钉到现在这个提交；`name@v1.2`（标签、分支、提交）、`/tree/main/packages/x`（连子目录）也认。写进去的照旧是压缩包的链接 + 哈希。
    `basalt update` 把按产物、标签、提交钉着的各自换成最新的（`selfhost/pkg/github.bsl`）；
  - `basalt add <链接> [名字] [--dir=子目录]`：下载、算哈希、写进 `package.jsonc` 的 `deps`（别的文字、注释照原样；名字默认是包自己 `package.jsonc` 的 `name`）；
    给的是本机的文件夹（`basalt add ../lru`）就记相对路径 `"path"`，不下载、没有哈希（自己定的，2026-12-31：头一次用自己另一个包时最先试的就是它）；
  - `import` 了没写依赖的包、同一个工作区里就有（2027-01-01，自己定的）：报错直接说它叫什么、该跑哪一句 `basalt add ../../kit`，编辑器的快速修复和
    `basalt fix` 都能替着往 `package.jsonc` 里加（只动那一处的文字，`json.change_at`）；
  - `basalt pack [文件夹] [--out=文件夹] [--url=前缀]`（自己定的，2026-12-17，用户要求照推荐完善包管理）：把包打成发布用的 `包名.tar.gz`（放在包的 `basalt-out/pack/`），
    打出内容哈希和一行可以直接贴进别人 `deps` 的 `"包名": { "url": …, "hash": … }`；
    打进去的是包里的文件，不含 `basalt-out`、`.` 开头的（`.git` 这些）、里面另有 `package.jsonc` 的子包；一层顶层目录是包名，
    时间、属主都写 0，同样的内容打出同样的字节；哈希和下载、解开以后算的是同一个（`std.compress.tar` 写、`std.compress` 压）。
    别的仓库发布时照这个模板（`.github/workflows/release.yml`：打 `v*` 的 tag 就打包、上传成 release 的产物；`<种子的标签>` 换成 `tools/seed.txt` 里最新的，带 `pack` 的从 2026-12-17 以后的种子起）：

    ```yaml
    on: { push: { tags: ["v*"] } }
    permissions: { contents: write }
    jobs:
      release:
        runs-on: ubuntu-latest
        steps:
          - uses: actions/checkout@v4
          - run: mkdir -p "$RUNNER_TEMP/basalt" && curl -fsSL https://github.com/kenconnet666/basalt/releases/download/<种子的标签>/basalt-seed-linux-x86_64.tar.gz | tar -xz -C "$RUNNER_TEMP/basalt"
          - run: |
              "$RUNNER_TEMP/basalt/basalt" pack --url="https://github.com/$GITHUB_REPOSITORY/releases/download/$GITHUB_REF_NAME" | tee pack.txt
              gh release create "$GITHUB_REF_NAME" basalt-out/pack/*.tar.gz --notes-file pack.txt
            env: { GH_TOKEN: "${{ github.token }}" }
    ```
  - `"path"` 和 `"url"` + `"hash"` 都写（2026-12-31，自己定的，同 Cargo）：旁边有那个文件夹就用它（几个仓库摆在一起改），没有的用钉死的那一版。
    给别人用的包引另一个仓库的包时这样写——只写 `"path"` 的，别人从 GitHub 加过去就找不到；
  - `"dir"`（第十三批）：包在压缩包里的哪个子目录（相对路径，不许 `..`），外面的项目能直接引用 monorepo 里的一个包；同一个压缩包按哈希只下载一份，
    几个子目录是几个包（认的是“链接#子目录”）；
  - 哈希算解开后的文件（相对路径 + 内容，`sha256-` 开头），不算压缩包（压缩方式变了不影响）；只有一个顶层目录时去掉它（GitHub 的源码包是 `仓库-版本/` 一层）；
  - 下载的包解进全机器一份的 `pkgs/<哈希>/`（Windows `%LOCALAPPDATA%\basalt\pkgs`，Linux `~/.local/share/basalt/pkgs`，`BASALT_PKGS_DIR` 改），只读，之后离线也能编；
    缺的在 `basalt build` / `run` / `test` 读依赖图时下载（打一行 `basalt: fetching …`），哈希对不上报错；
  - 下载和构建都不执行包里的代码（构建描述是 jsonc）；私有仓库的令牌 `BASALT_GITHUB_TOKEN`（只发给 github 的地址）、镜像 `BASALT_PACKAGE_MIRROR`（换掉 `https://github.com/` 这个前缀）从环境变量读；
  - 下载用 curl、解压用 tar（Windows 用 System32 里自带的；Linux 上 `.zip` 用 unzip）（自己定的：两个系统都自带，不用再编一个 HTTP 客户端）。
  内容哈希：文件按相对路径（`/` 分隔）的字节序排，每个依次喂 路径、0、8 字节小端的长度、内容给 SHA-256（自己定的，同存档）。
- **一个包在一次构建里只有一个版本**（用户 2026-12-09 定）：依赖图里同一个名字的依赖来源（链接 + 哈希，或者本地目录）不一样时报错（B004），列出谁要哪个，提示在根包的 `overrides` 里选一个。
  “同一个本地目录”按实际的位置认（2026-12-23，自己定的）：工作区在一个联接、符号链接底下时，同一个包一条路经链接、一条路是原来的路径，
  只读一次、用先见到的写法；走进工具链 std 的换成 std 那边的写法。包里的单个文件不一个个问（每个文件一次系统调用）。
  - `overrides` 换掉整个依赖图里同名的依赖，根包自己 `deps` 里的也算；可以写 `"url"` + `"hash"`，也可以写本地的 `"path"`（试自己改过的 fork）（自己定的）；
  - 两个包的 C 名字前缀一样时报错（B005：生成的 C 会撞名），在其中一个的 `package.jsonc` 里写 `"prefix"`；
  - 包的报错指到 `package.jsonc` 的行列；包和依赖有错时不检查代码（不然后面一串"名字没定义"）；
  - 外部包里的警告不报（自己定的：用户改不了它，同 Cargo 对 crates.io 依赖的做法）；本地 `"path"` 的包是自己的代码，照报。
- **只发源码，不发预编译的产物**（用户 2026-12-07 定）：用户在本机编，进本项目的缓存（第 4.3 节）。
- **包的目标**（自己定的，2026-12-14）：根包的 `"target": "spirv-vulkan"` / `"thumbv7em-none-eabihf"`——命令行没写 `--target=` 时按它编、`basalt check` 和 LSP 按它查
  （GPU 的计算核、固件这种只给一个目标的包；写明的 `--target=` 优先，认不出的名字报 B001）。计算核的目录自己一个包也让宿主的包 check / test 时不把它当宿主的代码读
  （有 `package.jsonc` 的子目录不算这个包的）；宿主的 `#gpu_module("kernels/k.bsl")` 照样按 `spirv-vulkan` 编它（syntax.md 第 19.2 节）。裸机的 `"memory"` 也只读根包的（第 19.3 节）。
- **纯 C 的包**：只有 `"c"` 那一节的包（比如 sqlite 的合并源码 + 头文件），别人照样 `deps` 引用、`import sqlite;`。
- **怎么拆**：文件 = 模块，一个职责，类型、实现、测试写在一起；包按职责和发布边界拆，不为编译速度拆；按层单向依赖：`std` → 基础（数学、容器）→ 引擎 → 界面库 → 应用 / 插件。
- **散文件**：不在任何包里的 `.bsl` 也能 `basalt run x.bsl` / `basalt test x.bsl`，算一个只依赖 std 的隐式包。
- **工作区**（用户 2026-12-11 定放在第十三批，做法自己定的）：文件夹里放 `basalt.workspace.jsonc`（`{ "members": ["std/core", "std/jsonrpc", …] }`，成员各有 `package.jsonc`），
  在它那里（或者把它当路径）`basalt test` / `check` / `build` 对每个成员跑一遍，有一个没过退出码就是 1；`build` 时成员的文件夹里有 `main.bsl` 的编它，别的只查。
  成员之间照常用 `"path"` 依赖；这个仓库的根目录就是一个工作区（`std/` 下的官方包，std.md 第 6 节）。

## 3. 测试和基准

```zig
test "解析数字" {
    try #expect(parse("42") == 42);              // 失败时打印原文和两边的值
}

test "空字符串报错" {
    try #expect_error(error.empty, parse(""));
}

const parse_cases = [_]Case{ .{ .text = "1", .want = 1 }, .{ .text = "42", .want = 42 } };

test "解析几组" for .{ .text, .want } in parse_cases {   // 表测试：每组单独跑、单独报（"解析几组[1]"）
    const parsed = try parse(text);
    try #expect(parsed == want);
}

bench "解析一万个数" {
    for i in [0..10_000) { _ = parse(nums[i]); }
}
```

- 测试写在源文件里，名字用中文；只在测试构建里编：测试块生成在**同一个模块 `.c` 的末尾**，能调本模块的 `static` 函数；普通构建里没有测试代码。
- 测试程序的 `main` 是生成的：一张表列出全部测试（名字、函数、所在的 `.bsl` 和行），运行时按表跑、筛选、打结果（syntax.md 第 18 节）；给文件夹（或者不给路径）的测试构建会把根包的文件都读进来（测试块写在哪个文件里都跑），依赖的包（std 也是）的测试块不查不跑（各包在自己的目录下 `basalt test`，工作区一次跑全部成员），可执行文件叫 `<名字>_test`。
- 表测试 `test "名字" for c in cases { … }`（用户 2026-12-08 定）：每一组是单独的一个测试，名字后面带它在 `cases` 里的下标（`名字[2]`，从 0 起），单独报、按名字筛得到单个；
  捕获同 `switch` 分支的（`|c|`、`|*c|`、`|.{ .input, .want }|`）。`cases` 要是数组（或指向数组的指针）：组数编译期就知道，测试表按组列出（自己定的，编译期求值第四批才有）。
  C 里测试函数多一个参数（第几组）：`bs_err app_test_1(size_t t1) { const app_Case c = app_parse_cases.items[BS_CHECK_INDEX(t1, 2)]; … }`，表里是 `{ "名字", nullptr, 文件, 行, app_test_1, 组数 }`。
- `basalt test [文件或目录…] [-- 名字片段…]`：给文件夹、不给路径是跑根包里的测试（不跑依赖的）；**给一个文件只跑这个文件里的测试块**，包里别的文件用到才读
  （2026-12-23 自己定的，以前给文件也是整个包：改完一处只想跑相关的那几条，整个包都编一遍、跑一遍太慢；`basalt bench` 一样）。
  名字里含任一个片段的才跑。给了几个路径就一个个来，有一个不过退出码就不是 0（`basalt check` 也能给几个）。
  **一个测试程序里几个线程同时跑**（用户 2026-12-11 定，“现在就改”；同 Rust 的测试框架默认并行）：线程数默认逻辑核数，`--test-threads=n` 改
  （工作区里同时跑几个成员时 `basalt test` 按分到的线程数转过去），有调试器挂着时一个个在主线程上跑（断点、单步）。每个测试的输出
  （`io.print`、`#expect` 和 panic 的说明、泄漏的报告）攒着，跑完按测试的先后打，几个同时跑也不交错；panic 只算那个测试失败；
  测试分配器每个测试一份。将本测试的 `testing.allocator()` 显式传给子线程，子线程的分配也记在本测试上。子线程自行调用 `testing.allocator()` 取到的是进程的公共状态。改全局状态的（环境变量、当前目录、固定的
  文件名或端口）打 `serial` 标签（`@tag(.serial)`），等并行的都跑完再一个个在主线程上跑。运行器是 basalt 写的（`std.diag.runner` 导出的 `bs_test_main`，
  测试构建自动读进来）。`bs_test_call` 管理分配器状态，C 的 `bs_test_invoke` 保留非局部返回点。按线程捕获输出和泄漏检查在 `std.diag.runtime`。用例 `run/test_parallel`、`run/test_allocator` 和 `run/test_context`。
  工作区（`basalt test` / `check` 在带 `basalt.workspace.jsonc` 的目录）：每个成员起一个子进程同时跑，输出攒好按成员的先后打，
  每个子进程的构建分到“逻辑核数 / 成员数”个线程（`--threads=n`：一个构建里同时编几个模块）；用户 2026-12-11 要 CI 的测试能并行就并行。
- **测试的标签**（用户 2026-12-12 定：测试打一个或几个标签，跑的时候按标签选、可以多选、可以去掉一些，比如 ci 里去掉慢的、阻塞的；
  原来的 `@slow` / `@serial` 统一成标签）：测试块（`bench`、`fuzz` 也一样）前写 `@tag(.ci, .net)`，名字随便起；用例语料里写 `// #tags: ci, net`
  （每项开头的名字是标签，后面可以接说明：`// #tags: slow：看时间`）。`basalt test --tags=ci,net,!slow,!blocking`、`basalt test-cases --tags=…` 按它选
  （做法自己定的：可以写几个 `--tags=`；不带 `!` 的取并集，有其中一个才跑，一个都没写就是全部；带 `!` 的去掉）；名字片段照旧再筛一遍。
  运行器认的两个：**slow**——没写 `--tags=` 时默认去掉（`--slow` 连它们一起跑），结果的最后一行写跳过了几个；**serial**——等并行的都跑完再一个个跑。
  选法在 `std.diag.test_tags`（`TagFilter`），测试的运行器和 `basalt test-cases` 共用。用例 `run/test_tags`、`sema/test_tags`。
  **标准的标签**（自己定的，2026-12-17，用户要求照推荐优化测试）：按“要什么资源、有什么代价”分，不按领域分（领域按包、按用例的目录分就够了）；
  别的名字照样能起，但下面这几个意思固定，CI 和本地都按它们选：

  | 标签 | 意思 | 默认 |
  |---|---|---|
  | `slow` | 跑一次好几秒以上、压测、模糊测试、比时间的、等外部的（见下一条） | 不跑；`--slow` 才跑 |
  | `serial` | 改进程的全局状态（环境变量、当前目录、固定的文件名或端口），不能和别的同时跑 | 并行的跑完再一个个跑 |
  | `net` | 要网络（连外面的地址；只连本机的回环不算） | 跑；没网络的机器 `--tags=!net` |
  | `gpu` | 要 GPU（建设备、跑计算核） | 跑；没有设备时测试自己跳过（`return error.skip;`） |
  | `process` | 起子进程（编程序再跑、调外部工具） | 跑；只想快速过一遍时 `--tags=!process` |
  | `ci` | 只在 CI 上有意义的检查（对照提交好的产物、看工作树干不干净） | 跑 |

  能并行就别标 `serial`：共用的临时文件放进独占的临时文件夹（`io.TempDir`），只登记一次的东西加锁（同 `llvm.target.init`），
  共用的缓存先在独占的地方做好、再改名搬进去（同 `llvm.emit` 测试用的运行时目标文件）。
- **跑的先后**：`basalt test-cases` 按上次各用例的耗时先派最慢的（LPT；记在用例目录的 `basalt-out/times.txt`，没记过的当最慢的先派），
  慢的不会排到最后拖着整轮收尾；结果照旧按文件的先后打（自己定的，2026-12-17）。
- **不进 CI 的测试**（用户 2026-12-08、12-11 定：长的、压测的、看时间的、别的不适合每次跑的不放进 CI）：打 slow 标签；CI（`ci.ps1`）只跑默认的那一遍，改到它们管的东西时手动跑。
  算“慢”的：跑一次要好几秒以上的（全仓库的对照、大语料）、压测和模糊测试（成千上万轮）、断言里比时间的（谁先到、等超时、用了多久）、等外部的（热重载装补丁、网络）。
  现在标了的：自举的装模块对照（半分钟）；用例 `run/futures`、`cancel`、`process`、`net`（看时间）、`hot`、`hot_tls`（热重载）、`fuzz_find`、`fuzz_minimize`（libFuzzer 跑一百万轮）。
  看时间、依赖先后的逻辑在 `io.SimIo`（虚拟时钟，std.md 第 3.3 节）上测就快、每次一样，进 CI（`run/sim_io`）；上面这几个测的是真的阻塞版 / 事件版，照旧打 slow。
  看时间的以后改用 `testing.SimIo`（虚拟时钟，第十五批）重写，就能回到 CI。
- **只在一个平台上的用例**（自己定的，2026-12-12）：行为本来就分平台的（`f128` 的数学函数要 C 库有，glibc 有、Windows 没有）在开头写 `// #only: windows` / `// #only: linux`，别的平台上算跳过。反过来的写 `// #not: wasm32, 32bit`（系统、架构、目标的短名字、`32bit`、`runner`，逗号隔开，后面写原因）。只查不跑的用例（`sema/`）带 `--target=` 时按那个平台查，哪台机器上都行（2027-01-01；以前悄悄按本机查，期望只在 macOS 上不一样的要等 CI 才知道），发版预检按 macOS 也跑一遍。
- 测试块只在测试构建里检查和生成（自己定的，同 Zig：普通构建不为测试花时间）；测试是返回 `!void` 的函数，表测试多一个 `usize` 参数（第几组）；
  入口模块里生成测试表（名字、函数、位置、表测试的组数、语料、标签）和 C 的 `main`，`main` 调运行器的 `bs_test_main`。
- `basalt test --format=json`（第十二批）：诊断是 JSON（第 4.5 节），测试的结果也是一行一个 JSON 事件（照 Rust 的 libtest `--format json`，给编辑器的测试视图读）：
  每个测试前 `{"type":"test","event":"started","name","file","line"}`、后 `{"event":"ok"|"failed","name","ms"}`（失败的带位置），最后
  `{"type":"suite","event":"finished","passed","failed","skipped"}`（`skipped` 是标签没选上的）；测试自己的输出、`#expect` 和 panic 的说明照旧是文字、夹在 started 和结果之间
  （读的一方把它们算在正在跑的测试上）。并行跑时一个测试的 started、输出、结果在它跑完后一起打出来，按测试的先后。用例 `run/test_events`。
- 只给测试用的声明写 `test const` / `test var` / `test threadlocal var` / `test fn`（从存档的规格带过来，2026-12-10 自己定的；用户 2026-12-18 定一个个写、不另加成组的块，import 整个文件一份）：只在测试构建里有，普通构建不检查、不生成、不进产物（也就不报"没用到"）；只给测试用的类型写 `test const T = struct / enum { … }`，它的方法跟着算测试代码；只在文件顶层，不能 `pub`（P001）；普通代码用到它报 S034（测试构建里也报：不然 `basalt test` 过了、`basalt build` 才找不到）。
- `#expect(条件)` 的值是 `!void`（配 `catch |err| return err` 用），哪里都能写（测试调的辅助函数里也行）；一个参数的是这个，两三个参数的是给优化器的提示（syntax.md 第 11 节）。
  断言失败由 `std.diag.expect` 写入当前测试的输出。浮点按 17 位有效数字显示，字符串从首处差异前最多 40 字节开始，最多展示 120 字节，控制字符按字节转义。长串另报两边长度和首处差异的字节下标。
  `#expect_error(error.x, e)` 要求 `e`（`!T`）返回指定的错误。`e` 只求值一次。失败时显示实际的错误，没出错时显示 `got no error`。
  `#expect_snapshot(v)`（第十五批，做法自己定的，同 Rust 的 insta、Jest）：`v` 写成文字（`{v}`）和存着的快照比，快照在测试文件旁边的
  `__snapshots__/<文件名>/<测试名>-<第几个>.txt`（一个快照一个文件，git 里看得清改了什么）。没有快照、不一样都算失败（打出值或者从第一个不一样的行起的差别），
  `basalt test --bless` 时写进去（新的快照也要 `--bless` 一次：CI 里不会悄悄接受）；运行器的 `expect_snapshot`，只在测试构建里有。
- 每个测试有自己的测试分配器：结束时没释放的报泄漏（打出分配处的 `.bsl` 行）。放错了的当场停下，说清是哪一块：`freeing a pointer 3 bytes into a block of 10 bytes allocated at a.bsl:74 (…), which was already freed at a.bsl:77 (…)`——多半是留着缓冲里的一段、缓冲先放了（最近放掉的 256 块都记着在哪要的、在哪放的）。测试 panic 了（跳过了清理）时它起的线程可能还在跑：
  没还的块留着、再要的照给，不带崩后面的测试（2026-12-25；原来那些线程报 “out of memory”，整个测试进程没了，看不到是哪个测试没过）；
  正常结束却没等线程的，那个线程再要内存时停下来说 “join it before the test returns”。
- `panic`（越界、`.?` 没值、`#expect` 以外的断言……）用 `longjmp` 跳回测试表，这个测试算失败、后面的照跑；
  真崩溃（访问违例、栈溢出）不接：先打出正在跑的测试名、退出，用 `basalt test --debug 名字` 在调试器里单跑那一个（看的是 `.bsl`）。
- `basalt bench [--time=秒] [--save=名字] [--baseline=名字] [--tags=…] [-- 名字片段…]`：`-O2` 编，运行器是 basalt 写的（`std.diag.bench` 导出的
  `bs_bench_main`，第十五批；做法自己定的，思路同 Criterion、Google Benchmark）。每个 `bench` 块先跑一遍预热（返回了错误算失败、别的照跑），
  再一批批加倍估出一次多久，按它定每个样本跑几次（一个样本约占预算的 1/50），采样到用完预算（默认 0.5 s；至少 10 个、至多 100 个样本）：
  ```
  排十六个数: 31.2 ns ±1.1% (mean 31.6 ns, min 30.8 ns; 52 samples × 16384 runs, 2 outliers)
    vs last: 6.0% faster (33.2 ns → 31.2 ns)
  ```
  打中位数和离散（MAD 占中位数的比例）、平均、最快、样本数 × 每个样本的次数、离群的个数（四分位距 1.5 倍以外）。**基线**：每次的结果按名字合进
  `<输出目录>/bench/last.json`，下一次和它比；`--save=名字` 另存一份，`--baseline=名字` 改和那份比（比如改之前 `--save=main`，改完 `--baseline=main`）。
  中位数的变化不超过噪声（两边离散之和，至少 2%）说没变，不然打快了 / 慢了多少（数字是方向，不做卡死的门槛）。`--format=json` 每个打一行 JSON。
  不进回归测试；用例写 `// #bench`（跑两遍、只比不变的几段，`run/bench`）。
- 编译器自己的测试：生成的 C 做快照（`tests/snapshots/`，编译器一改、C 变了一眼看到，`--bless` 更新）；`tests/cases/` 里的程序编了跑、比输出。

## 4. 构建

### 4.1 命令和流程

| 命令 | 做什么 |
|---|---|
| `basalt build` | 编根包，出可执行文件或库，标准输出打产物的路径；`--tests` 只编测试程序不跑（编辑器里调试测试用）；`--release --remarks` 打出优化备注（内联、向量化、循环展开做了 / 没做什么、为什么，位置在 `.bsl`，只有用户自己的包里的；llvm.md 第 5 节） |
| `basalt run [x.bsl] [参数]` | 编完就跑，文件后面的参数交给程序（同 `go run`；以 `-` 开头的、没写文件的放在 `--` 后面）；`--leaks` 看有什么没放（2027-01-02 自己定的，见 4.1 节末尾）；`--hot` 按函数打补丁的热重载（syntax.md 第 20 节） |
| `basalt test` / `basalt bench` | 第 3 节 |
| `basalt fuzz [x.bsl] [-- 名字片段]` | 把一个模糊测试块交给 libFuzzer（syntax.md 第 18 节）；`--minimize` 只精简语料（libFuzzer 的 `-merge`） |
| `basalt debug [--batch] [--lldb] [--exe] 路径 [-- 参数]` | 默认编 debug 档再调试。Windows / Linux x86_64 和 macOS ARM64 用自研调试器，其他平台或显式 `--lldb` 走工具链的 LLDB 和 `runtime/basalt_lldb.py`。路径是已经编好的带符号程序（PE、ELF、Mach-O）时直接打开它，不编（`--exe` 是不看开头、一律当程序）。路径写成进程号（`basalt debug 1234`）是附加到那个正在跑的进程，见第 4 节。 |
| `basalt add <链接> [--dir=子目录]` | 加外部依赖 |
| `basalt remove <名字>…` | 从 `deps` 里去掉，别的文字照旧 |
| `basalt check [路径]` | 只查（读、检查、C 的传法），不生成不链接；test 块也查（第十三批） |
| `basalt doc [路径] [--out=目录] [--html]` | 把入口所在的包里各模块 pub 的声明和文档注释（syntax.md 第 1.2 节）生成 Markdown（`selfhost/driver/commands/docgen.bsl`）：一个模块一个文件（模块说明、函数的签名和文档、类型的字段 / 成员 / 变体和 pub 的方法、常量），再加 `index.md`；默认写到 `basalt-out/doc`，不等检查通过。`--html`（2026-12-29，自己定的，`docsite.bsl`）写成一个网站：左边各模块和这一页的声明，按 `/` 搜全部的名字，代码上了色，亮暗跟着系统；就是一堆文件，双击 `index.html` 能看，放到哪个静态的地方都行（`basalt doc std/core --html`：98 个模块不到一秒） |
| `basalt fmt [--check] [路径…]` | 格式化（`selfhost/syntax/format.bsl`；不写路径、路径是工作区时改每个成员，同 `check`）：只有一种格式、只动空白——记号之间的空格按种类和语法树里的角色定、缩进 4 个空格、连续的空行并成一行、去掉行尾空白；写的人换的行和注释照原样留，超过 120 列的行（汉字算两列）从外往里拆，规则在下面；格式化完再切一遍词和原文比，记号或注释对不上就不动；语法错的文件报出来、不动。`--check` 只列出要改的、退出码 1 |
| `basalt fix [--check] [--only=S102,…] [--guesses] [--names] [路径…]` | 查一遍，把诊断里带的改法改进文件（不写路径、路径是工作区时改每个成员；第九批）。`--only` 只改这几种编号的（2026-12-13 加的：批量改写法时，别的警告的改法——没用的变量加 `_` 这些——不跟着改）：只给改了不会变意思的（没用的 import 删掉、没用的局部变量改成 `_名字`、没用的返回值前面加 `_ = `），只改给的路径底下的文件（文件夹：它里面的；一个文件：它所在的包。2026-12-25 收紧的：以前只排除下载来的包，`deps` 里写了 `path` 的依赖——另一个仓库里的包、编译器自己的包——会跟着被改，在界面库里跑会改到主检出的 selfhost）；提示级的诊断带的改法也改；编辑器里是同一份改法的快速修复。`--check` 只列出来、退出码 1。`--names`（2026-12-28 加的）：改法套完、能编了，再把不合命名约定的名字（S107，驼峰写的）连用到的地方整包改掉；改不了的（接口的方法、新名字这里已经有了）列出来说为什么。平常不带它：字段名会进 JSON。编辑器里是 S107 上的快速修复（`ide/naming.bsl`） |
| `basalt explain <编号>` | 报错编号的说明和例子（`build/explain.cpp`，单元测试查编译器里用到的编号都有说明） |
| `basalt clean [--out-dir=…]` | 删产物目录（默认 `basalt-out/`） |
| `--time-trace`（build / run / test …） | 构建各阶段的时间写进 `basalt-out/time-trace.json`（同 clang 的 `-ftime-trace`，LLVM 的 TimeProfiler）：读包、解析、检查、每个模块的生成和每个 pass、链接；在 Perfetto 或 `chrome://tracing` 里看 |
| `--comptime-profile`（check / build / test …） | 编译期求值花在哪（自己定的，2026-12-23：量 ORM 的大测试文件时解释执行占三成，采样只看得到解释器自己）：查完往 stderr 打两张表——函数按自己的步数（不算它调的）、连它调的一起的步数（递归的函数每一层都算一遍，会比总数大，看自己的那一列）、调了几次；求值的地方（comptime 表达式、常量的初值、编译期的实参）按总步数。步数是解释器数的（一句、循环的一轮、一次调用各一步，同 `#eval_quota` 的单位） |
| `basalt lsp` | 语言服务器（常驻进程的一部分，daemon.md 第 1.3 节） |
| `basalt mcp` | 给 AI 代理的 MCP：检查、按行看类型、按名字和行找声明 / 引用、改名、编译 / 运行 / 测试、调试（daemon.md 第 1.3 节；仓库根的 `.mcp.json` 登记成项目级的） |
| `basalt dap` | 在标准输入输出上提供自研调试适配器（Windows / Linux x86_64、macOS ARM64）。`launch.program` 指向已有的可执行文件，VS Code 和 CLion 的 basalt 插件会先编译 `.bsl`。程序输出经 `output` 事件返回，程序不能从协议管道读输入。 |
| `basalt stacks <进程号 \| x.dmp> [--locals]` | 从外面抓一个正在跑的进程每个线程、每个停着的协程的调用栈，不停它；`--locals` 连每一层的变量 |
| `basalt profile app.bsl`、`basalt profile <进程号>`、`basalt profile --run 程序 参数…` | 时间花在哪：每毫秒采一次样，按函数（`--self` 按自己花的）、按行（`--lines`）、调用树（`--tree`）看；`--cpuprofile=文件` VS Code 直接打开（火焰图、点得到源码），`--folded=文件` 给别的火焰图工具；`--under=函数`、`--not=函数` 只看（不看）经过它的；`--memory[=文件]` 顺带看内存占得最多的那一刻是谁要的；Ctrl+C 停下来报 |
| `basalt size <产物 \| x.bsl> [--functions \| --generics] [--top=N] [--json=文件]` | 产物里谁占多大（同 bloaty、cargo-bloat）：各节，再按模块、按函数，或者泛型的各个实例合起来；别的系统的产物也能看 |
| `basalt print <进程号 \| x.dmp> 式子… [--frame=N]` | 正在跑的进程里全局变量现在的值；给 `--frame` 看那一层的局部变量 |
| `basalt heap <进程号 \| x.dmp> [--over=秒 \| --since=旧.dmp \| --record] [--top=N]` | 一个 basalt 程序的大块内存是哪里要的，占得多的在前；`--over` / `--since` 看两个时刻之间谁涨得多 |
| `basalt snapshot <进程号> [x.dmp] [--full]` | 给正在跑的进程存一份转储（Windows）：每个线程的栈、停着的协程各自的栈顶（2026-12-30 起，崩溃时自己写的那份也带），`--full` 带上全部内存；上面两个命令能看它，WinDbg、LLDB 也能打开 |
| `basalt env` | 自研适配器可用时 `dap` 是编译器本体的路径，传入 `dap` 子命令启动。输出 JSON，clang、lldb、lldb-dap、运行时目录和 LLDB 格式化器各自探测，缺的字段省略。组件不全时仍返回可用的路径和宿主目标 |

**换行的标准**（用户 2026-12-22 定要有；规则自己定的，参考 rustfmt、prettier）：一行最多 120 列，编辑器的竖线也画在 120。短的行不动——不会把写的人分开的几行合回去；超宽的行从最外层开始拆，拆一层放得下就停：

| 超宽的是 | 拆成 |
|---|---|
| 一行里几条语句、一行写完的语句块 | 每条语句一行 |
| `if (…) a else b` | `else` 前面换行；当语句用时 `else` 和 `if` 对齐，当值用时多缩一层 |
| `if` / `while` / `for (…) 一句` | 那一句换到下一行，多缩一层 |
| `or` / `and` | 在它前面换行（这一层有 `or` 就只拆 `or`） |
| 两边都长的 `a == b`、`a catch b`、`a ?? b` | 在运算符前面换行 |
| 方法链 | 头和第一个调用留在原行，后面每个 `.方法(…)` 一行 |
| `switch` 的分支 | 一个分支一行，并列的模式（`.a, .b =>`）排满再换行 |
| 参数、字段、元素 | 一项一行；没有字段名、lambda、`{ … }` 的（普通参数、数字表）排满再换行；最后一项是 `{ … }`、`.{ … }` 时括号贴着，不多缩一层 |

```zig
const picked = try db.from(User)
    .where(|u| => u.age > 18)
    .select(|u| => .{
        .name = u.name,
        .published = u.posts.where(|p| => p.published).count(),
    })
    .to_list();
```

`if (…)` 的条件换行时比语句块（或者另起一行的后半句）再深一层，看得出哪里是条件。注释、长字符串不拆（报错的话拆开就搜不到了）。`tests/cases` 不格式化：用例按行号核对输出。

命令行连常驻进程（用户 2026-12-09 定，[daemon.md](daemon.md)），由它来编、跑测试、打包；它没在跑时命令行在自己的进程里一次性跑同一套流程（CI、干净构建走这条），结果一样。流程：

1. 读 `package.jsonc`，找齐依赖（缺的下载）；
2. 前端：解析、检查整个程序（检查用到的那些声明）；
3. 每个模块直接生成 LLVM IR、过校验、优化、出目标文件（一个模块一个，线程并行；内容是确定的：顺序、名字稳定，不带时间戳），要看 IR 用 `basalt dump llvm`；
4. 包里的 C / C++ 源文件和运行时在进程里的 clang 编（按第 4.3 节的键查缓存，命中的不编）；
5. lld 链接，出 `basalt-out/bin/`。

#### 自研调试器

运行 `basalt debug tests/debug/hello.bsl`，依次输入 `b add`、`cond 1 b >= 2`、`c`、`p b`、`bt`、`delete 1`、`c`。

终端里这一行能左右改、按上下键翻以前打过的、按 Tab 补全（头一个词是命令，`b` 后面是程序里的函数，`p` 后面是变量和字段；有几个时再按一次列出来）；
脚本从标准输入喂进来的不打提示（2027-01-02）。
会在第五行停下，形参 b 为 2，调用者在第十二行。断点也可以写成 `b hello.bsl:12`。用 `help` 列命令，`breaks` 看断点和命中数，
`list` 看当前行及前后源码，`bt` 看调用栈，`frame 1` 切到调用者（`frame 0` 回到当前帧），`locals` 看选中帧的局部变量，`p 对象.字段` 看字段值，`watch 对象.字段` 观察写入，`threads` 和 `thread 线程号` 切换查看，`s` 单步一条指令，`i` 步入、`n` 步过、`f` 跳出当前函数。`coroutines` 列出停着的协程（停在同一个地方的一条，写着几个），`coroutine N` 切过去、直接站到自己代码的那一层，`bt`、`locals`、`p` 看的就是它（2026-12-28；编辑器的线程列表里也有）。
`q` 或输入结束会关闭调试会话并收掉未结束的程序。程序自己退出时打印退出码，命令返回该码（大于 255 时返回 1）。

**内联的调用**（2026-12-28，做法同 LLDB）：调用那一行的头一条指令已经在被内联的函数里面时，算停在调用的那一行——条件、`locals` 都按那一层认；
`n` 把它整个跨过去，`i` 才进门（参数已经放好），`f` 走到它外头。`if`、`switch`、循环合流的地方不显示没执行过的行：
DWARF 记第 0 行，CodeView 没有第 0 行，记成那个语句的 `}`（`selfhost/llvm/debug.bsl` 的 `merged`；测试 `tests/debug/doors.bsl`、`lines.bsl`）。

值照语言里的样子显示（`std/diag/debugger/values.bsl`；做法自己定的，和 lldb 的格式化脚本 `runtime/basalt_lldb.py` 显示的一样）：
枚举是成员的名字（`.blue`），可空是里面的值或者 `null`，错误联合是值、`ok`（`!void`）或者 `error.too_big`，带标签的联合是 `.rect = { w = 2, h = 3 }`，
位域按位读，`[]u8` 是字符串，元素是数的切片列出头 8 个（`len=2 [4, 5]`）。取字段和下标时自动穿过指针、可空、错误联合和联合：
`p node.next.name`、`p maybe.x`、`p shape.w`（写 `shape.rect.w` 也行）、`p list.items[0]`；这一层自己的字段照样取得到（`maybe.has`、`s.len`、`shape.tag`），
`std` 的容器列出装着什么（指针指着的、结构体里嵌着的也是），`Atomic` 是里面的值，`Duration`、`DateTime` 是打印出来的样子。
`p.*` 是往里走一层。指针可以带下标（`argv[1]`，照 C 的算法，不查界）。编辑器里点开指针、可空的指针、联合看到的直接是里面那个结构体的字段。

`b 函数名` 认全名、末尾的几段（`b main`、`b Form.render`），泛型函数不用写实参：一个断点落在它的每个实例上（`breakpoint 1 at 0x… (2 places)`），
几个模块里同名的函数也都落；有一字不差的名字时只落那一个，自己的代码和标准库里都有这个名字时只落自己的（`b check` 不停在 `std.crt.linux.sys.check` 里）。
被内联掉的函数一样能断（2026-12-29）：贴在几处就落几处，停在它里面，`bt` 里标着 `[inlined]`——标准库在 debug 档也是优化过编的，release 档更多。
`b main` 是自己写的那个，不是编译器造的 C 入口。gdb、lldb、WinDbg 的习惯叫法也认（`run`、`info locals`、`tbreak`、`x/16 p`……），`b 10` 是停着的这个文件的第 10 行。

命令行 `p`、断点条件和编辑器监视（`std/diag/debugger/expr.bsl`）支持字段路径、整数和小数、括号、`+ - * / %`、比较、`!` `and` `or`、`as`（`f32` / `f64`、各种宽度的整数、`bool`）、
`??` 和 `catch`（左边是空的 / 是个错误时用右边），例如 `p (name.len + 2) * 3`、`p w * 0.5 + 1`、`p (ratio * 100) as i32`、`p maybe ?? 0`、
`cond 1 b % 2 == 0 and !done`（2026-12-24 起；原来只有整数、一次比较）。有一边是小数就按小数算。
同一天又加：位运算和移位（`& ^ | ~ << >>`，只对整数，优先级照语言的——比比较紧，`flags & 4 != 0` 是 `(flags & 4) != 0`）、
`is` / `is not`（`cond 1 shape is .circle`、`p r is not error.eof`，同 `==` / `!=` 后面写成员、错误、null）、路径里的 `.!` 和 `.*` 能写进算式（`p size.! + 1`）；
调程序里的函数时，能改的切片可以当只读切片的参数传（`p total(list.items)`：`[]T` 给 `[]const T`）。
指针的变量（`*T`、`?*T`）指着结构体、联合时，地址后面带上它现在的内容：`node: *Node = 0x5ffe30 -> { name = "head" len=4, next = 0x5ffe58, … }`——
只带一层（里面的指针还是只有地址，不顺着链表走），写到两百来个字就停；以前只有地址，要看内容得再 `p node.*`。
程序里没有这个函数（没人调过、没编进去）时，调试器自己答得上来的两样：`p list.len()`（容器、切片、字符串：就是显示出来的 `len=`）、
`p #tag_name(shape)`（枚举成员、联合现在装的那一种的名字）。
下标可以是算式（`p xs[i + 1]`、`p rows[n - 1].name`；以前只收十进制的数），`List` / `RawList` 直接取第几个（`p list[1]`，就是 `list.items[1]`）；
`HashMap` 按键取：`p ages["tail"]`、`p ids[7]`、`p ages[name]`（键写字面量——字符串、数、`.成员`——或者一个算得出来的值，拿它显示的样子去比），
没有这个键是找不到；`p ages.get("tail")`（有是值、没有是 `null`，类型写成 `?V`）、`p ages.contains("tail")`（`Set` 也行）没编进程序时调试器自己答。
调试器不在被调试的程序里算哈希，是一格一格地找：只看头 65536 个格子。
调用能夹在算式里（r401；以前整个式子得是一次调用）：`p xs[xs.len() - 1]`、`p ages.get("tail") + 1`、`p total(list.items) * 2`。
调试器自己答的那几样（`.len()`、`.get`、`.contains`、`#tag_name`）哪里都能写，条件断点里也行（`cond 1 names.len() == 2`）；
被调试程序里的函数只在人自己敲的式子里调，条件、监视、悬停照旧不调。
算式里枚举、指针当整数用（`cond 1 color == 2`、`cond 1 next != null`），可空的数直接用（`cond 1 maybe == 9`）。条件不是 0 / false 就算成立。
`==`、`!=` 的右边还可以是文字、枚举成员、错误的名字、`null`，按名字和内容比：`cond 1 field.name == "mail"`、`cond 1 node.color != .blue`、
`cond 1 result == error.too_big`、`cond 1 shape == .rect`（联合只比变体）、`cond 1 maybe == null`；文字整段读出来比，不受显示长度的限制。
数组、切片的下标是数或者算式，可与字段及整数运算组合，例如 `p packet.samples[1]`、`p stack[top - 1]`、`cond 1 packet.samples[0] + packet.serial == 2`。
算不出来时说是哪一步（2026-12-28 起）：`no variable 'nosuch' here`、`main.Obj has no field 'x'; it has next, marked, is`、`it holds .class now, not .closure`、`[7] is past the end: it has 3`。数组预览最多 8 个元素，编辑器按 `indexedVariables` 请求分页，单次最多 4096 个元素。
换个进制看：`p/x regs[1..4]`、`p/b flags`、`p/o mode`、`p/c ch`，结构体、数组里的整数一起换，负数照类型有几位写补码；也能像插值里那样写在后面：`p board:x`、`p mask:08b`，监视里同样（2027-01-01）。编辑器里“显示为十六进制”走 DAP 的 `format.hex`。
切出一段：`p xs[1..3]`、`p xs[2..]`、`p stack[0..top - 1]`（两头可以是算式），一段里再切、再取（`p memory[pc..][0..4]`、`p xs[i..][k]`），元素一个个列出来（一次最多 64 个）。元素是结构体、联合的切片，变量本身也列头几个
（最多 4 个、两百来个字为止：`fields: []const Field = len=3 [{ name = "width" len=5, … }, …]`）。
std 的容器照装着的东西显示（`std/diag/debugger/containers.bsl`；最外面一层；同给 LLDB 的格式化器 `runtime/basalt_lldb.py`）：`List` / `RawList` 是装着的那些（`List(u8)` 是字符串），
`Deque` 从头到尾按顺序，`HashMap` 是 `len=3 { 键: 值, … }`，`Set` 是 `len=1 { 键 }`；取字段（`p m.count`、`p xs.items[1]`）、在编辑器里展开看到的还是它自己的字段。
指着一个函数入口的指针带上 `(fn 名字)`，指着有名字的全局变量、接口的表的带上 `(名字)`（不写 `fn`：原来一律写成 `fn`）。
`until 函数名` / `until 文件:行`（`u`）跑到那里停下：下一个临时的断点、继续，停下以后（停在哪都算）撤掉，那里本来有的断点不相干（留着，它的条件不成立也照样停）；
`jump 行` / `jump 文件:行` 把下一条要执行的语句挪到那一行（2026-12-25；各家 IDE 的“设执行点”，编辑器里是 DAP 的 gotoTargets / goto，VS Code 右键的“跳到光标处”）：
中间的代码不跑、变量照现在的样子，往回挪就是再跑一遍，从出错的那一行挪开就不再把那次出错交给程序。只能在停着的那个函数里挪；那一行没有代码时是后面最近有代码的一行；
优化过的构建里变量在寄存器里挪来挪去，挪过去以后的值不一定对得上。`complete 式子` 列出打了一半的式子能接成什么（`std/diag/debugger/complete.bsl`，DAP 的 completions：
VS Code 的调试控制台里打 `node.` 就列字段）：局部变量和形参、点后面的字段（穿过指针和可空）、联合现在装着的那一种、容器的 `len()`、哈希表的 `get(` `contains(`、程序自己的函数（标准库和 C 的不给）。
看机器那一层（2026-12-25，自己定的；`std/diag/debugger/machine.bsl`，写法照 lldb、gdb、Delve 里各自短的那种）：
- `step`（`s`）走进调用，`next`（`n`）走过去，`stepi`（`si`）是一条指令（2026-12-29 照 gdb、lldb 的叫法改的；原来 `step` 是一条指令，步入叫 `into`，这个写法还认）。
  `step 名字`：一行里有几个调用时只进叫这个名字的，别的跑过去（`draw(size(4), tint(7), name)` 停着，`step draw`）；一直没进去就停在下一行。编辑器里是 DAP 的 stepInTargets：
  名单从停着的那一句的语法树里收，套着的块和 lambda 的体不算。
- `reg` 列出这一帧的寄存器（外层的帧由展开表还原，只有调用前后不变的那几个可信），`reg rip` 只看一个；指着函数里面的带上 `<函数 + 0x偏移>`。编辑器里在“变量”下面单独一栏。
- `x 哪里 [字节数]` 看内存：变量（切片是它的元素、指针是指着的、别的是它自己）、寄存器、`0x地址`，都能 `+` / `-` 一个数（`x rsp + 8 16`）；读到不能读的地方为止，下着断点的字节给原来的。编辑器里是 readMemory / writeMemory。
- `disas [函数 | 0x地址] [条数]` 反汇编，默认是这一帧的函数、从头到尾，标着源码行和停着的那条，调用、跳转写目标的名字；`break *0x地址` 在一条指令上下断点。编辑器里是 disassemble、
  setInstructionBreakpoints 和按指令单步。反汇编用编译器带着的 LLVM，头一次用到才载；调试器的库本身不依赖它（`Disassembler` 是一个接口，由 `selfhost/llvm/disasm.bsl` 填）。

`up` / `down` 往外、往里换一帧（同 `frame N`）。日志断点（2026-12-24）：命令行里 `log 编号 消息`（消息空着是去掉；`breaks` 里带着那句话），给代理的调试工具在断点的写法后面加 ` log 消息`（`main.bsl:30 log n={n}`，前面还能有 ` if 条件`），调试适配器（DAP）认 `logMessage`：到了不停，把那句话写到调试控制台接着跑，`{式子}` 换成它现在的值（局部变量、字段、算式，后面能带格式：`{x:.2}`、`{n:04x}`；字符串写的是内容，`{s:?}` 才带引号和长度；算不出来的原样留着；`Debugger.log_text`）。求值时写插值字符串也行，和程序里的一样：`p $"{name}: {total / n:.1}"`（2026-12-31，和日志断点同一份，`expr.bsl` 的 `interpolate`；哪个洞算不出来就说那个洞）；单步走到它上面的照样停，`until` 要去的那里正好是日志断点时也照样停。**同一个地方能下几个断点**（2026-12-24；以前一个地址只有一个，后下的和先下的是同一个：条件互相盖、`until` 碰上条件不成立的断点就一路跑完）：各有编号、条件、次数，到了各判各的——日志的打它的话，另有一个该停的就停在它上（报编号最小的那个）；写进程序里的断点指令还是一个地址一份，这个地址上最后一个断点撤了才拿掉（`Debugger` 里分三张表：`points` 断点、`places` 落在哪、`bps` 断点指令；`passed` 是刚停下时该停的那几个）。MCP 的 `debug_step` 也收 `until`；直接用调试器库的是 `Debugger.run_to_line` / `run_to_function`。
断点下好、列出来（`breaks`）时写明落在哪一行、哪个函数和它的条件：给的那一行没有代码时落在后面最近的有代码的一行；同一行在贴进调用处的函数
（`io.println($"…")`）里的那部分不另算一个落点（原来 continue 一次还停在同一行）。找不到时说是没有这个函数、还是那一行以后没有代码。
断点下在 `switch` 的分支那一行（`.rect => |q| q.w * q.h`）时捕获的变量已经有值：给它赋值的那几条指令记在 `switch` 那一行上
（`selfhost/front/sema/switches.bsl` 的 `prong_body`；原来这一行的第一条指令就是赋值，停下时看到没初始化的内存）。
整数按有溢出检查的 i64 计算，不执行赋值。设置条件时检查语法，命中时读不到变量或计算失败会停下供检查。

给程序的标准输入（2026-12-23，做法自己定的；Windows、Linux）：编辑器和 MCP 里调试时程序的标准输出是管道，标准输入现在也是
（`launch_captured`；以前接的是空设备，程序一读就是结尾）。库里是 `Debugger.send_input` / `end_input`；它停着时写的先存在管道里（64 KB），
接着跑时读到。三个入口：命令 `input 一行` 和 `eof`（`cli.bsl`，MCP 的 `debug_eval` 的 commands 也用它）；编辑器的调试控制台里敲
`> 一行`（`>` 后面的一个空格不算）和 `>eof`——用 `>` 开头是因为变量也可能叫 `input`，程序跑着、正等输入时也能敲；MCP 的 `debug_start`
的 `stdin`（一开始就给的，写完就关；没给时照旧一读就是结尾，不会停在那等）和 `stdin_open`（留着给后面的 `input` / `eof`）。
终端里的 `basalt debug` 不经这条管道：程序自己读终端。macOS 还没接。

调用程序里的函数（`std/diag/debugger/call.bsl`，做法自己定的；Windows、Linux 的 x86_64）：整句是一次调用时，命令行的 `p` 和编辑器的调试控制台
会真的去调——`p add(1, n * 2)`、`p greet("bob")`、`p list.len()`（方法：值当第一个参数，也能写 `List.len(list)`）、`p make(3)`（返回结构体）、
`p make(3).x`、`p self.peek(0).name.len`、`p a.first().next()`（结果接着往下走，2026-12-28 起：先算出来放在它的栈上，后一次调用从它下面开始）、`p len(tail("hello", 3))`（实参里再调一次）、
局部的闭包、字段里的回调（`Fn` 值：`p scaled(2)`，它带着的上下文当第一个参数传，捕获的变量照样用得上）、`p twice(i32)(4)`（泛型函数要写是哪个实例）、动态库里的 C 函数（`p bridge_add(5)`）。参数能写：算式、变量和它的字段、`&变量`、`.枚举成员`、
`true` / `false` / `null`、小数、`"文字"`（放到它的栈上，调完就没了）；要结构体、数组的地方给变量（传它的地址），要指针的地方给结构体也行。
做法是存下停着的线程的全部寄存器，照编译器的调用约定摆好参数（成对的拆两个、结构体传地址、返回结构体的多一个指着空地的参数），返回地址
写成一个不能执行的地址，放开跑到它在那儿出错为止，读返回值、把寄存器原样放回去。调用期间断点都不停；函数自己崩了、别的线程出了事，
一样放回去并说明。条件断点、监视、悬停不调函数（那是自动一遍遍算的）。要知道的几件事：被调用的函数改了内存、拿了锁，不会还原；
停在异常上时不能调；接口值、128 位整数、f16 / f80 / f128 当参数或返回值的函数不调，报错；release 档里没导出的函数可能被编译器按它仅有的
几处调用改过（参数换成常数、去掉）：去掉参数、把指针参数换成值的，DWARF 里有标记（`DW_CC_nocall`），Linux 上认得出、报错不调；
PDB 没有这个标记，只是把参数换成常数的哪边都没有标记，调出来的不一定对——要调就用开发档。macOS 没做（远程协议、ARM64 的调用约定）。

macOS ARM64 需要 Xcode 的 `debugserver` 和配套的 `.dSYM`，进程控制通过本地套接字完成。可用 `LLDB_DEBUGSERVER_PATH` 指定系统服务的绝对路径，否则通过 `xcrun` 和 `xcode-select` 查找。寄存器命令用 `reg pc`、`reg sp`、`reg fp` 或 `reg cpsr`，需要 LLDB 时加 `--lldb`。

调试动态库时先停在加载完成后的调用点，再用 `b 函数名` 或 `b 源文件:行` 下断点。Windows 会核对 PDB 的签名和版本，
Linux 读取已映射的 ELF 和 DWARF。macOS ARM64 使用库旁边的 `<库名>.dSYM`，核对 dyld 报告的 UUID、Mach-O 和符号文件；卸载或同一地址换库后清除旧符号及断点。DWARF 4 的 `.debug_loc` 按当前指令地址选择变量位置，位置不可用时不沿用之前的寄存器。栈顶的通用寄存器标量可读，不能对它下内存观察点。

`--batch` 从标准输入读同一套命令，不打提示符；有命令不行的接着跑后面的，最后返回 1。交互时输错后可以接着调试。
例如在 PowerShell 里运行 `@('b add', 'c', 'bt', 'q') | basalt debug --batch tests/debug/hello.bsl`。

**附加到正在跑的进程**（自己定的，2026-12-31；Windows、Linux x86_64，macOS ARM64）：`basalt debug 1234`。先停在那一刻，之后和自己起的一样——
下断点、单步、看变量、改变量；`c` 让它接着跑，跑着时按 Ctrl+C 再停下来，`quit` 放手：断点都拿掉，它接着跑。调试器意外没了它也不跟着没。
它的输出、输入还是原来那边的。编辑器里是 DAP 的 `attach`（`processId`）：VS Code 的 `launch.json` 写
`{ "type": "basalt", "request": "attach", "name": "附加" }`，按 F5 从列表里挑；断开是放手，按“停止”才结束它。MCP 的 `debug_start` 给 `pid`。
Linux 上附加不是自己起的进程，要 `/proc/sys/kernel/yama/ptrace_scope` 是 0（发行版大多是 1），报错里写着怎么改；
Windows 上别的用户的、提了权的进程要同样的权限。macOS ARM64 由 `debugserver --attach` 去附加，要开了开发者工具的授权。已经有调试器跟着的附加不上，只能用下面 `stacks` 这些旁观的。

#### 看正在跑的进程（用户 2026-12-22 要的：内存转储和抓调用栈）

程序卡死、内存一直涨时，不用重开、不用调试器附加上去（`selfhost/driver/commands/inspect.bsl`，做法自己定的）：

- `basalt stacks 1234`：逐个线程停一小会儿读它的栈，查符号在放开以后；栈一样的线程合在一起，处理器用得多的在前。
  停着的协程接在后面（2026-12-28）：写服务的程序一千个连接是一千个协程，线程上只看得见事件循环在等。协程串在 `std.core.co` 的花名册里（起一个多 10 ns），
  抄出每个的栈顶几 KB 再慢慢展开。现在认 x86_64 的 Windows 和 Linux。
  没有符号的系统库给出导出的函数名（`ntdll.dll!NtDelayExecution`）。Windows 和 Linux 都行（Linux 要能 ptrace 它）；macOS 还没做。
- `basalt profile 1234 --seconds=10`：采样看时间花在哪，和 VTune 的用户态采样一个原理（`std/diag/debugger/profile.bsl`）：每毫秒看一遍，
  只停刚才真用过处理器的线程，停的时候只取寄存器、把栈拷走，放开以后再展开，全采完了才查符号。给 `.bsl` 时按发布版编了再跑，`--run` 起一个编好的程序，都从头采到尾；
  Ctrl+C 停下来、把采到的报出来（2026-12-25）。`--cpuprofile=` 写 V8 的 `.cpuprofile`（自己定的：VS Code、浏览器的开发者工具、speedscope 都认）：
  调用树、每次采样落在哪个节点、隔了多少微秒，几个线程的各在自己名字的节点底下，没有线程在跑的那段是 `(idle)`；多写一样 `lineTotals`
  （节点的每一行连它调的一起有几次），界面库的 IDE 标在行号旁边用。
  `--memory`（2026-12-26，`std/diag/debugger/memory.bsl`）：一起来就让它每要一大块都记（占得多了记得粗一点：过 32 MB 每 64 KB、过 512 MB 每
  256 KB 记一次），每一轮读一个数看占了多少，涨到新高（一下多出二十分之一，或者停在新高上不动了）才把整张表拿回来；最后报占得最多的那一刻是哪几处要的，给了文件名就写成 JSON
  （占用跟着时间的线、那一刻的几处和调用栈），界面库的 IDE 画成线和矩形树图。拿它看编译器查自己：476 MB，其中语法树节点按最大的一种占地方、
  两个小检查各为走一遍语法树攒一张 12 MB 的表，改完 408 MB。
  `--size=文件` 顺带写一份产物的大小（同 `basalt size --json=`），界面库的 IDE 一次剖析就有时间、内存、产物三样。
  按硬件事件采样（缓存没命中、分支猜错）要处理器的计数器：现在用 VTune，计划 Linux 接 `perf_event_open`、Windows 接 ETW（要管理员）。
- `basalt size app.exe`（2026-12-26，`std/diag/sym/sizes.bsl`）：不用跑它，从调试信息里取每个函数的机器码多大——PE 照 RSDS 找同一次链接的 PDB
  （旁边的、改了名的、链接时写下的路径，签名对得上才用），ELF 读自己的 DWARF，Mach-O 读旁边的 dSYM；内容一样、链接时合成一份的只算一次。
  头一次看编译器自己就看出 `llvm.Api.load` 一个函数 130 KB（九百多个接口逐个写了取地址的代码），改成名字表加一个循环。
- `basalt heap 1234`：4 KB 以上的块（区、变大的列表、分配器拿的页最后都是要一大块）加起来超过 256 MB 以后，程序自己每要够 256 KB 就记一次调用栈
  （`std/core/mem/owners.bsl`），这个命令把表读出来；去掉分配器、列表那几层以后，往上 5 层（`--depth=N`）一样的合在一起。没到这个数时只多一次原子加；想从头记就在程序里写 `mem.owners.record_from(0)`。
  `--over=30` 隔 30 秒看两次、`--since=旧.dmp` 和以前的转储比，涨得多的在前——找谁在漏；还没到 256 MB 的程序用 `--record` 从外面打开记录。
- `basalt run --leaks x.bsl`（已经编好的 debug 程序设 `BASALT_LEAKS=1`）：`heap.gpa()` 给的每块都记着在哪要的，程序结束时把没放的按那一行合起来报——
  `24 bytes in 3000 blocks, allocated at show.bsl:9 (show), called from main.bsl:22 (main)`，块数多的多半是循环里漏的；
  放了两次、给的大小不对、指到一块的中间，当场停下说那块在哪要的、头一次在哪放的。就是测试分配器换到了平常的程序上（状态在运行时里，
  `std/diag/runtime/test_alloc.bsl`），不用重编，只有 debug 档问这一句；`Arena` 自己要的大块也算，里面的不单算。WebAssembly 拿不到调用栈，只报总数。
  编译时不报切片漏放：分配器是不是一个区、程序是不是跑完就退，那里看不出来（safety.md 第 3 节）。
- `basalt stacks 1234 --locals`、`basalt print 1234 counter app.config.port`：看变量。发布版也行：全局变量照样读；
  局部变量按调试信息里“这一行时它在哪个寄存器、哪个栈槽”取，外层函数的靠展开栈一层层还原调用前后不变的寄存器
  （拿编译器自己的发布版量过，一次抓到的 80 个变量里 31 个有值，参数多半都在），真被优化掉的写 `<optimized out>`。
- `basalt snapshot 1234 x.dmp --full`：写的时候它停着，写完接着跑；1 GB 大约 1.8 秒。不带 `--full` 的只有线程和栈（几十 KB），
  代码和只读数据回头从磁盘上同一份程序里读（时间戳对不上的不用），全局变量当时的值就没有了。Linux 用系统的 `gcore`。
- 自己的调试器（`basalt debug`、DAP、MCP）求值时也能直接写全局变量的名字：`counter`、`app.counter.x`。

### 4.2 编译档

| 档 | 生成 | 运行时检查 | 调试信息 |
|---|---|---|---|
| 开发（默认） | LLVM `-O0`（局部变量都在栈槽里，调试器都看得到） | 开 | 完整（调试器看 `.bsl`） |
| `--release` | LLVM 的 O2 + ThinLTO | 关 | 完整（见下） |
| `--release --checks` | 同上 | 开（同开发档） | 同上 |

- **release 档也留着查问题要的东西**（用户 2026-12-21 定）：
  - panic 和崩溃的调用栈每层都有函数名、文件和行，内联进去的函数也展开成各自的一层。编译器自己造的函数（C 入口 `main`、给 C 的转接）也写调试信息：
    LLVM 把有调试信息的函数内联进没有的里面时会把位置全抹掉，整个程序内联进 `main` 以后调用栈就只剩一行。
  - 错误返回追踪照记（syntax.md 第 10.2 节）。只在出错的路上走，编译器自己量不出变慢，可执行文件大 1.7%。
  - `--checks` 留着下标、溢出、切片这些运行时检查。编译器自己的发布版就带着它：检查 basalt-query 的 `sqlite/exec_test.bsl`、`selfhost/front` 各慢 3%～6%，文件反而小 8%。
  - 调试器里断点、单步、调用栈都能用；值已经不在了的变量列出名字、写 `<optimized out>`。Windows 上看得到的比 Linux 少：
    LLVM 写 CodeView 时，有一处是常量的变量（`var sum = 0` 这种）别处的位置也一起丢掉，只剩那个常量，不能当真，所以也写 `<optimized out>`。

- 机器码都由 LLVM 出（用户 2026-12-19 定，去掉了 BIR 和自己的后端；toolchain.md 第 3 节）。x86_64 的 Windows、Linux 上不链 C 库的程序默认由自己的链接器链（ELF、PE 和 PDB），
  碰到不认的、别的目标、ThinLTO、热重载、插桩的照旧 lld。构建脚本编的编译器本体是 LLVM 的 release 档（`-Pgo` 再按 PGO 编）。

- **开发档里也优化的包**（2026-12-28，自己定的）：运行时检查和调试信息照旧，只是机器码按 O2 出，单步进去时有的变量看不到。
  - 标准库默认就是：开发档的程序里 JSON 读写快 4～5 倍、Blake3 快 10 倍、压缩快 7 倍、哈希表快 4 倍，头一次编多 0.2 秒，可执行文件还小一半（750 → 320 KB）。
    同 Rust 发的标准库。正在改的那个 std 的包不算（它是根包）。
  - 根包 `package.jsonc` 的 `"optimize"` 点名：`{ "phys": "O2", "*": "O2", "std": "O0" }`，名字最具体的算；名字要是这次构建里的包、档只认 `"O0"` / `"O2"`，不然报 B001。
  - 包自己的 `"c": { "optimize": "O2" }` 只管它的 C / C++：包着 Jolt、SQLite 这种大库的，作者最清楚没人会单步进去。根包点了名的听根包的。
  - 泛型实例跟着使用方的模块。`run --hot` 里 `.bsl` 照旧 O0：函数是一个个换的，内联进别处的换不掉。
- **`package.jsonc` 里写了没人读的键是错**（B001，2026-12-28 自己定的）：`"dependencies"` 写了等于没写，报的却是后面找不到包。给相近的、别处的叫法（`dependencies` → `deps`）；
  给人看的几个（`description`、`license`、`repository`……）不报，下载来的包不查（可能是给更新的编译器写的）。编译器认的键和 `schemas/package.schema.json` 有测试比着。
- LLVM 的 release 档的 ThinLTO：编和链都加 `-flto=thin`，链接时的后端按文件并行，结果缓存在 `basalt-out/cache/lto`（`--thinlto-cache-dir`，再链接时没变的不重编）。
  没人引用的函数、常量不进产物（`--gc-sections`，2026-12-26）：LTO 自己删不干净——C 的数学函数、`memcpy` 这些名字后端随时可能生成调用，它不敢删，
  运行时的模块（`std.crt`）又不进 LTO。所以运行时模块里每个函数、每份常量单独一段（不合并的 COMDAT，`target.split_sections`），包里的 C 按
  `-ffunction-sections -fdata-sections` 编，链接器看过机器码再丢。打印一句话的程序 160 → 81 KB（剩下的多半是崩溃时翻调用栈的代码），
  编译器自己 8.55 → 8.10 MB。热重载的符号全导出，不丢。
- 都加 `-std=gnu23 -fwrapv -fno-strict-aliasing -ffunction-sections -fdata-sections`，链接加 `--gc-sections`，release 档再加 `--icf=all`（泛型实例每个用到的文件一份 `static`，一样的机器码合成一份；开发档不合，调用栈里的名字才不乱，syntax.md 第 12 节）；Windows 只用 llvm-mingw 的 `x86_64-w64-windows-gnu` 目标（UCRT），加 `-gcodeview` 和 `-Wl,--pdb=` 出 PDB，链接时 `-Wl,--strip-debug` 去掉 exe 里 mingw 的 CRT 带进来的 DWARF（留着的话 lldb 只读它、不看 PDB，断点落不到 `.bsl` 上）；Linux 出 DWARF。
- `--debug-c`：不写 `#line`，在生成的 C 上调试。

### 4.3 缓存

- 每个项目自己一份：`basalt-out/cache/`（用户 2026-12-09 定，不做全机器共享的目标文件缓存），`basalt clean` 删掉。
- basalt 模块的目标文件（第九批做了，`cache/obj/`）：键是没优化的 IR（bitcode）+ 影响优化和后端的选项（档位、消毒器、入口、覆盖率、热重载、目标）+ 编译器（可执行文件的大小和修改时间）的 Blake3（128 位）。命中的不再校验 IR（键按 IR 的内容算，命中的就是以前校验过的那份）。
  生成 IR 很快、慢的是优化和出目标文件；按 IR 算不用记依赖关系（别的模块改了签名，用到它的模块的 IR 自然变了），自己定的。
  热重载要优化完的模块记指纹、`--remarks` 要备注、“再过一遍 O2”的自查要优化完的模块，这三种不走缓存。
  release 档的普通构建缓存的是 ThinLTO 的 bitcode，链接时 lld 的 ThinLTO 另有自己的缓存（`cache/lto/`，lld 自己清理）。
  几个程序共用（2026-12-25，自己定的；用例语料几百个小程序最明显）：没有出处的类型（切片、可选、`anyopaque`）和编译器补的函数，调试信息的文件写 `<builtin>`——
  原来写成 0 号模块，那是入口文件，它的名字进了近一半标准库模块的 IR，每个程序都得各编一份（第二个小程序要新编 95 份，现在 2 份；有测试盯着）。
  几个构建同时要同一份时一个编、别的等它（`begin_making`）。运行类用例空缓存跑一遍：发布档的编译器 101 → 59 秒，快速档的 157 → 74 秒。
  用例语料一个进程里跑几百个构建，标准库这一轮里又不会变：它的文件（`load.Frozen`：内容、在不在、文件夹里有什么）、语法树（`SharedParses`，同常驻进程）、
  看过是好的目标文件各记一份，大家共用——采样看三成时间在开、问、关文件。53 → 45 秒。
  清理（自己定的，`driver/build/cache.bsl` 的 `prune_cache`，至多二十分钟一次）：一周没用的删掉；还多于 2 万个、或者超过 4 GiB 时从最旧的删起（同 ccache 的 `max_size`：
  编译器自己一改所有模块的键都变，CI 的工作树一天跑十几遍能攒到五万多个，Windows 上一个文件夹里文件太多时建文件、找文件都慢，用例那一步从两分钟拖到四十多分钟）。release 档一个小程序第二次构建 3.1 s → 1.6 s（debug 版的编译器，剩下的是前端和链接）。
- 包里的 C / C++ 多的时候（没编过的四个以上）几个一起编，各起各的 clang 进程；少的照旧在进程内一个个编（2026-12-26 自己定的：进程内的 clang
  有全局状态，同时只能跑一个。Jolt 一百四十个源文件从六分钟到三十秒）。核对头文件变没变时，一次构建里每个文件只问一次系统、只读一次。
- 包里的 C / C++（2026-12-22 加的，自己定的，同 ccache 的直接模式；`cache/c/`）：编的时候让 clang 列出读过的每个文件（`-MD`，连系统的头文件），
  目标文件按“参数 + 这些文件的内容”起名，下次内容都没变就直接用；大小和修改时间没变的不重读。以前没有缓存，程序改一行，包里的 C 就全部重编——
  界面库带着 HarfBuzz 时每次 95 秒。认不出的只有一种：头文件搜索路径靠前的地方后来新放了同名的（ccache 也这样）。
- 整个程序没变（2026-12-13 加的，自己定的）：每个模块的路径和文字、包的 `package.jsonc`、编译档、目标、CPU 档、编译器算一个指纹，和上次一样就直接用上次的目标文件清单
  （`obj/<档>/<程序>-<它路径的哈希>/objects.fp`：一个程序一份，2027-01-02，以前同一个包里轮着编两个就互相作废），不生成 IR、不载 LLVM；要这次生成过程的（备注、钩子、转储、覆盖率、`@vectorize(.require)` 的查）不走这条。
- 链接（2026-12-13 加的，自己定的）：目标文件（缓存里按内容起名的只看路径，别的看大小和修改时间）、链接参数、输出的路径、编译器的指纹和上次一样、
  上次链出的 exe 没动过（缓存里 `cache/link/` 的一份 `.link` 记着它的大小和修改时间；2027-01-01 以前在成品旁边），就不再链接；要链时直接起 lld：clang 驱动算出的 lld 命令（crt 文件、库的绝对路径）
  按“除目标文件以外的参数”缓存在 `cache/link/`，以后不再经驱动（它光探测文件、再起 lld 就要 0.25～0.6 s），参数写进响应文件（也在 `cache/link/`）。
  运行时都在 std 里，没有要另编的 C（2026-12-17 以前 `basalt_rt.c` 在另一个线程上和各模块同时编，冷的构建 Windows 上它一个就要 1.5 s）。
  量过（2026-12-13，Windows，debug 档，用户把 `C:\code` 和工具链的目录加进了杀毒软件的信任区）：打印一行的小程序没改再 `run` 1.5 s → 0.41 s、改一行 1.5 s → 1.0 s；
  selfhost 没改再 `build` 3.0 s → 0.95 s、不用缓存 5.6 s → 3.8 s。剩下的大头：起进程、读和检查（小程序约 0.35 s）——常驻进程做（daemon.md 第 1.3 节），
  链接本身约 0.5 s，其中起 lld 进程、再载一遍 LLVM 的部分进程内的 lld 省掉了（小程序改一行 0.85 s → 0.70 s，daemon.md 第 1.1 节；
  编译器这次没载 LLVM（整个程序没变）时本来就不链；`BASALT_LLD_PROCESS=1` 退回起 lld 进程）。
- 整个构建没变（2026-12-24 加的，自己定的；`driver/build/fresh.bsl`）：上面两条快路走上了，没改再编还是要把模块装一遍、查一遍——
  界面库带语言服务的演示窗口（约 450 个模块，不带常驻进程）没改再编 6 秒：装模块 0.7 秒、检查 3.8 秒（其中 1.3 秒是每次重编着色器的计算核）、
  重链 0.7 秒（包里的 C 的目标文件每次命中都被 touch，以前链接的戳把它的修改时间算了进去；现在缓存里按内容起名的都只看路径）。
  现在编成一次就留一份记录（`cache/fresh/<键>`）：读过的每个模块文件、列过的每个文件夹（里面的源码多了少了）、每个包的 `package.jsonc`、
  `#embed_file` 的文件、C 头文件模块读过的头文件各一行（大小、修改时间），包里的 C 指到它的目标文件的清单（按内容比），`#gpu_module` 的计算核
  指到它自己的记录，最后是产物。下次同样的构建（键：在哪跑的、编什么、每个选项、找 std / 包 / 工具链的环境变量、`-o`、编译器自己、工具链）
  先比这些，都没变就直接交回上次的产物：不装模块、不检查、不载 LLVM。量过（发布版的编译器，机器空闲）：上面那个演示窗口没改再编 6.0 秒 → **0.6 秒**
  （`BASALT_FRESH=0` 关掉这条是 5.2 秒：不重链、着色器走它自己的记录省下的）；改一个组件文件后第一次 6.3 秒、再编 0.64 秒。
  对照工具（带 C，约 300 个模块，调试版的编译器）6.7 秒 → 0.6 秒，一个组件库测试没改再跑 1.6 秒 → 0.55 秒。宁可多编一遍、不交回过时的产物：要过程的（钩子、备注、转储、计时）、插桩的、热重载的构建不记；
  打出来的诊断一条条也记着，走这条路时原样再打一遍（警告每次都该看到；`--quiet` 时没写成字的不记，`--deny-warnings` 有警告时照常走）；有文件是刚改的（修改时间离开始读的时刻不到 50 毫秒，时间只到秒的文件系统是 2 秒；开始读的时刻只精确到秒、
  往前取整）这次不记——所以在源码的文件夹里第一次建输出目录的那次、改完马上编的那次常常不留记录，再编一次才留。常驻进程里查好的程序本来就留着
  （`live.bsl`），不走这条。没盖住的和链接的戳一样：`-l` 链进来的系统库换了内容；网络盘的时钟和本机差得多时“刚改的”判不准。`BASALT_FRESH=0` 关掉。
- **留着的构建认得 `#gpu_module` 的计算核**（2026-12-28）：以前拿编出来的 SPIR-V 和源文件的文字比，永远“变了”，用界面库、引擎的程序在常驻进程里每次都从头来——
  一个数据库浏览器（界面库 + SQLite，约 600 个模块）改一行再编 7.6 秒（没优化的编译器），改成问它自己那次构建的记录以后 2.1 秒。没读到的 `#embed_file`、没编过的计算核也记着，
  后来有了、改好了会从头来（以前会一直报上次的错）。链接器手里已经有的目标文件不再一个个问在不在（按内容起名，不会变）。`BASALT_LIVE=why` 说出为什么没接着上一次的。
- `--profile` 带的 Tracy 客户端（C++）：编出来的目标文件放在**全局的缓存**（`%LOCALAPPDATA%\basalt\cache\<平台>tracy` 这类，`BASALT_CACHE` 可以改），所有项目共用。
- 包里的 C / C++ 源文件：按内容和 clang 实际读到的头文件算（ccache 的 direct 模式，第五批）。
- 读 C 头文件的结果（翻好的 basalt 源码、`static inline` 的包装；第十二批做了）：同上按 clang 实际读到的头文件缓存（`cinterop/clang.cpp` 的 `cache_lookup` / `cache_store`，
  和编 C 源文件共用一份），键是编译器自己、clang、目标、参数、头文件名和 `strip_prefix`，放 `cache/c-import/`（LSP、MCP 没有输出目录，用根包下的 `basalt-out/cache`）。
  `windows.h` 这样的大头文件 clang 读一遍要一秒，每次构建、LSP 每次重新分析都要；缓存以后读 windows.h 的小程序 debug 版的编译器构建一次 1.34 s → 0.97 s（剩下的是链接）。
  预编译开头（PCH）不做（自己定的）：读头文件有了缓存，剩下用到大头文件的是包里的 C 源文件和包装，它们本来就按内容缓存、只在改了的时候编一次；
  等有包里很多源文件都 include 大头文件、改得又勤时再做。
- 下载的包是全机器一份（第 2 节），那是源码，不算这里的缓存。

**增量编译**（用户 2026-12-21 定做，`selfhost/driver/build/live.bsl`）：常驻进程和 `run --hot` 里，查好的整个程序和每个模块的目标文件做完不放，下次同样的构建接着用。

- 只动了函数体：在原来的程序上只重查那几个函数（daemon.md 第 1.4 节的增量检查），只重新生成用得到的模块——改了的文件自己、它的泛型实例生成在的模块、体里贴了它的代码的模块；测试构建还有入口模块（测试表里记着行号）。
  别的模块连 IR 都不出，直接用上次的目标文件，然后链接。
- 文件夹的修改时间变了不算多了少了文件（编辑器多是先写临时文件再改名），比的是里面有哪些源码文件。经 `basalt build` 量的（编译器自己，约 340 个模块，2026-12-22）：从头 4.6 s、改一个函数体 1.13 s、没改 0.47 s、加一个声明 2.7 s。
- 动了声明、多了少了文件、改了包的配置或 `#embed_file` 的文件：放掉，从头编（按内容的缓存照旧管用）。
- 留最近用过的两份；要生成过程的（`--remarks`、`--coverage`、PGO、模糊测试……）、GPU 目标不留。
- 和从头编的只差一样：别的模块的调试信息里，改了的文件里声明的类型的行号还是上次的；函数、变量、语句的都对。
- 核对：`basalt dump live <入口> <文件>` 在函数体里一处处改、每次都编，没重新生成的模块也重出一遍 IR 和上次比，漏了就报。

### 4.4 热重载（`basalt run --hot`）

写法和做法见 [syntax.md](syntax.md) 第 20 节：按函数打补丁（用户 2026-12-09 按建议定，取代早先的 cr.h 整个 DLL 换），第八批做了。和构建有关的：

- `basalt run --hot` 的程序是开发档加三样：函数入口留补丁位、符号全导出（Windows 另出导入库 `<exe>.a` 给补丁链）、带上 `std.diag.hot`（`builtin.hot` 为真，`std.sys.startup` 起热重载的线程）；
  目标文件放 `obj/debug_hot/<程序>-<哈希>`，补丁的放 `obj/debug_patch/<程序>-<哈希>`（同时热重载几个不互相盖），补丁本身和请求在 exe 旁边的 `<exe>.hot/` 里。
- 旧版本不卸载（用户 2026-12-09 定，同 Live++）：存着的函数指针指到旧入口，旧入口已经改成跳到新的；每个补丁多占一份 DLL 的内存。
- 包里的 C / C++ 不热重载（改了提示重起）；它们和程序链在一起、全局变量只有一份，补丁照样按名字调它们。
  早先为 cr.h 定的“第三方库编进不热重载的 `deps` DLL”不用了（按函数打补丁不换整个程序，没有两份全局变量的问题）。
- 不要求程序有帧循环：下次调进来就是新的（正在跑的 `main` 本身换不了）。
- 两头都是监听，不轮询（2026-12-21）：编译器监视源文件夹，运行中的程序监视放补丁的文件夹；没有文件监视的系统（macOS）每 50～100 ms 看一次。
- 接着上次查好的程序做（上面的增量编译）：存一次盘只重查变了的函数、只重新生成它们所在的模块，再按指纹挑出变了的函数链成补丁。

### 4.5 报错和警告（用户 2026-12-09 定）

```
error[S0123]: 类型不匹配：期望 u32，拿到的是 i64
  --> src/app.bsl:12:20
   |
12 |     const n: u32 = total;
   |                    ^^^^^ 这里是 i64
   = 改法：total as u32（装不下时 debug 档会停）
```

- **编号**：每种报错有固定的编号（`S` 语义、`P` 语法、`L` 词法、`C` C 头文件、`B` 构建），`basalt explain S0123` 打出详细说明和例子；编号不复用。
- **一次报完**：出错后接着检查（语法错从下一个语句、声明接着来），同一个根因只报一次（比如一个类型写错，用到它的地方不再连环报——指着、装着它的 `*T`、`[]T`、`?T` 也算；字面量里写了没有的字段就不再报缺哪个字段），最多报 50 条。
- **位置**：泛型实例里出错带"从哪里实例化"的整条链；C 头文件里的错指到头文件的那一行；`catch |err| return err` 出错的路径在运行时另有错误返回追踪（syntax.md 第 10.2 节）。
- **改法**：能确定怎么改的带上改法；编辑器里一键应用，命令行 `basalt fix` 全部应用。自己定的：只给意图明确、只有一种改法、改了不会悄悄变意思的——
  警告：删没用的 import、没用的局部变量改成 `_名字`、没用的返回值加 `_ = `；错误（第十二批）：语句末尾缺的 `;`（下一个记号另起一行时）、
  不是可选的值上的 `?.` 改成 `.`、已经是指针的可选值和错误联合上的 `|*x|` 改成 `|x|`、不是调用的值没用上加 `_ = `、
  没有载荷的变体写成了 `U{ .x = … }` 改成 `U.x`、从能取地址的值造接口值加 `&`。要猜意图的不给（字面量该是什么类型、丢掉的错误怎样显式处理）：
  说明里写着怎么改，人来挑。
  **拼错的名字**（2026-12-23）：不认识的名字 / 函数 / 类型、没有的字段 / 方法 / 成员、模块里没有的，报错末尾接 `did you mean 'x'?`
  （候选是那个位置能写的名字，最像的怎么算照 rustc、TypeScript：编辑距离不超过名字长度的三分之一，相邻两个字对调算一步，
  只差大小写、下划线的最像——`startsWith` 是 `starts_with`；再看是不是别的语言、别的库里的叫法——`append` 之于 `push`、
  `length` / `size` 之于 `len`、`dirname` 之于 `parent`、`extend` / `addAll` 之于 `append_slice`、`atoi` 之于 `parse_int`、`rfind` 之于 `last_index_of`，
  它比差一两个字的优先（`rfind` 不是 `find`）；意思一样的词在检查器的 `sema/phrasebook.bsl`，同 rustc 的 `rustc_confusables`；`std.core.text.Nearest`），带一个“换成 x”的改法——它是**猜的**（`fixes` 里 `"guess": true`）：
  编辑器里列出来给人挑、不当首选，`basalt fix` 不套用，加 `--guesses` 才套（自己定的，同 rustc 的 MaybeIncorrect）。`basalt fix` 改完再查一遍、到没有可改的为止（最多 16 遍）：一条语句的语法错只报第一处，改掉它后面的才报出来。
  同样是猜的、给人挑的（r402）：`switch` 漏了成员（S021）——缺的各补一个分支，里面先写 `#panic("todo")`（上一个分支没写逗号的补上；
  一行写完的 switch 不给）；`var n = 3;` 没有类型可落（S006）——整数写 `: i32`、小数写 `: f64`；错误联合、没有 `format` 的类型直接插值（S002）——
  洞里写上 `:?`。这三条报错的话里本来就说了该怎么改，只是以前没挂成改法。
  r403 接着补了五条（拿一份常见错误的清单逐条看“有没有能点的改法”查出来的）：给 `const` 赋值（S009）——声明换成 `var`
  （写了类型的局部变量是确定的改法；`const k = 5;` 这种没落地的常量以前说成“只有变量能赋值”，现在说它是 `const`，换成 `var` 时连 `: i32` / `: f64` 一起写，是猜的；
  模块里的 `const` 也是猜的）；`for x, i in xs` 一个序列两个捕获（S010）——补上 `, [0..)`，第一个捕获叫 `i`、`idx`、`index` 这类名字的补在前面（`[0..), xs`）；
  可空的值、可能出错的值后面直接取成员、调方法（S002）——`?.` 和 `.!.` 各一条；`void` 的函数里 `return 值`（S002）——去掉值；
  结构体字面量缺字段（S002）——以前一个字段报一条、都指着同一处，现在合成一条（`missing fields 'h', 'deep' of 'Size'`），改法把缺的补在最后一项后面：
  数写 `0`、`bool` 写 `false`、可空的写 `null`、文本写 `""`、结构体写 `.{}`（它缺的下一遍再补），别的先写 `#panic("todo")`。
  照 Zig、Rust、C、Go 写的整个程序多半一次改对（2026-12-26，自己定的）：`std.mem.eql(u8, a, b)` → `a == b`、`@intCast(x)` → `x as T`、
  `const Allocator = std.mem.Allocator;` → `import`、`for (xs, 0..) |x, i|`、格式串加元组、`match`、`println!` 这些各有改法；
  标准库的名字和函数在 `front/sema/from_zig.bsl`，内建在 `syntax/zig.bsl`，十六个程序改之前、改之后的样子在 `driver/commands/foreign/`。
  C 的声明、函数头、`typedef`、`#define`、`(double)x`、`do … while`，Go 的 `for`、`(T, error)`、`if err != nil` 在 `syntax/foreign_c.bsl`；
  C++、Java、C#、Swift、Kotlin 的（2026-12-28）——`std::vector<int> v = {1, 2};`、`Map<String, Integer> m = new HashMap<>();`、`int[] xs = new int[10];`、
  `std::cout << …`、`record Point(int x)`、`guard let`、`when`——在 `syntax/foreign_oo.bsl`，整句换成这里的写法；
  TypeScript、Rust 的（同一天）——class 里不写 `fn` 的方法、`type Mode = 'a' | 'b'`、反引号的模板串、直接写在文件里的语句（挪进 `main`）、`use std::…`、
  `#[derive]`、带数据的 `enum`、`impl` 块（搬进类型里），Go 的 `import ( … )`、`type … struct`、`func (r Rect) …`——在 `syntax/foreign_script.bsl`；
  `printf`、`fmt.Println`、`console.log` 这一族在 `front/sema/foreign_calls.bsl`，都换成一个插值串。整数变窄（`as i32`）只当猜的。
  代码里的制表符一个文件只说一次，改法一次换完，`basalt fmt` 直接认。
  一条诊断上有几条改法时它们是几种里挑一种，`basalt fix --guesses` 只套排在前面的那条（以前都套、撞在同一处）。
  枚举没有这个成员、又没有长得像的名字时，成员不多（8 个以内）就列出来（`Mode has no member 'quick' (it has fast, slow)`）。
- **差一步就对的说出那一步**（2026-12-23）：类型对不上（S002）时常见的几种在后面接半句——可空的值（`??`、`.!`、`if (x) |v|`）、
  可能出错的值（`try`、`catch`、`.!`）、该传地址（`&x`）、该解引用（`.*`）、切片当指针（`.ptr`）、数组当切片（`&x`）、
  只读的切片 / 指针不能变成可写的、bool / 枚举 / 整数之间写 `as`、条件里要 bool（`x != 0`）、单引号和双引号用错；
  不能赋值（S009）的说出是什么：切片的 `len` / `ptr`、调用返回的临时值的字段；给 `const` 的局部变量（它的字段、元素）赋值说出名字、
  带“声明处的 `const` 换成 `var`”的改法，参数说出是参数，`for` 的项说它是拷贝、要改元素用 `for *x in …`。
  还有（2026-12-23，用例 `sema/near_misses.bsl`）：`if (x = 1)` 说比较写 `==`（带改法）；`const c: Color = red` 这里要的枚举有这个成员，说写 `.red`（带改法）；
  `for x in list` 说遍历它的 `.items`（带改法）；`io.println(n)` 给了数 / bool / 枚举，说放进 `$"…"`（带改法）；`+` `*` 碰到 `?T` / `!T` 带“先取出来”的那半句。
  别的语言里随手就调的函数和对象（`sema/phrasebook.bsl` 的 `functions_elsewhere`，用例 `sema/other_languages5.bsl`）：`len(xs)` → `xs.len`、`sizeof(T)` → `#size_of(T)`、
  `int(x)` → `x as i32`、`sqrt` / `min` / `abs` 这些 → 前面加 `#`、`range(n)` → `[0..n)`（都带改法）；`str(x)`、`printf`、`malloc`、`exit`、`assert`、
  `console.log`、`Math.sqrt`、数组上的 `map` / `filter`（从 `seq.items(xs)` 开始）只说这里怎么写。C 式的数数循环 `for (var i = lo; i < hi; i++)` 照
  `for i in [lo..hi)` 接着解析、循环体照常查；`hi` 是名字、数、取字段时带改法（调函数的每圈重算，换成区间只算一次，不带）；`for i in 0..n` 同样接着解析、带改法。
  指针、错误、空值（用例 `sema/near_misses2.bsl`）：`p->x` 说用点、`(*p)` 说写 `p.*`、Rust 的 `f()?` 说前面写 `try`、Zig 的 `orelse` 说写 `??`（都带改法；
  后两种照 `try` / `??` 接着解析，后面用到这个值不连带报错），文本的 `.equals` 说用 `==`。
  有错误（语法的也算）时不报 S117（“不会出错、去掉 `!`”）：坏掉的函数体里“没有会出错的地方”是假的，`basalt fix` 照它的改法会把对的签名改坏。
  别的语言的 switch（用例 `sema/other_languages6.bsl`）：C 的 `case 值: 语句… break;`（几个 `case` 叠着是几个值共用一个分支）和 `default:` 整个分支带一处改法
  （`值, 值 => 语句,`，几条语句的套上 `{ }`）、照这里的分支接着解析；Rust 的 `_ =>`、Java / C# 的 `default =>`、`.circle(r) =>`（`.circle => |r|`）、分支后面写了 `;` 的同样带改法。
  块当值（用例 `sema/other_languages21.bsl`）：Rust / Kotlin 的 `if c { a } else { b }`——if 的分支是只有一个值、没有分号的块，说“块没有值、去掉花括号”，
  带改法、照里面那个值接着解析（原来每个分支报“缺分号”再连带一条 S002）；里面有分号、赋值的，以调用、块结尾的（多半只是漏了分号）不算（`parser.if_branch`）。
  `for (k, v) in m`：圆括号里一对名字、后面没写 enumerate 的多半是映射的键和值，把映射的写法（`for e in m { … e.key … e.value … }`）也说上（原来只说下标）。
  `struct(T) { … }` 说带类型参数的类型怎么声明（`const Stack(T: type) = struct { … };`；括号里是位宽的照旧说 packed）；Zig 的 `anytype` 当类型说写 `$T`（`any`、`auto` 原来就有说法）。
  `a.free(xs)`：接口的方法调错了个数、声明它的模块里另有同名的函数时说那个函数（`mem.free(a, xs)`；`spelling.module_function`）。
  `Shape.circle(2.0)` 说联合体的值写 `Shape{ .circle = 2.0 }`，枚举和写成文本的成员名（`c == "red"`、`const c: Color = "red"`）说写 `.red`（都带改法）；
  参数个数不对时接着说参数都叫什么（`m.put("a", 1)`：`its parameters are (a, k, v)`）。
  声明和字面量（用例 `sema/other_languages7.bsl`）：返回类型前的 `:`（同 `->`）、`[1, 2, 3]`（改法带上类型 `[_]i32{ … }`）、C 的 `{1, 2, 3}`、`s[1:3]`、`s[-1]`（`s[^1]`）、
  `x => …` / `(x) => …`（`|x| => …`）、`List<i32>`（`List(i32)`）、`for x of xs`、`for (x in xs)` / `for (const x of xs)` / `for (auto x : xs)`、`foreach`、
  `if c then a else b` 都带改法，多数照这里的写法接着解析；`fn f<T>(…)`、`{"a": 1}`、`do … while` 只说这里怎么写。
  `basalt fix` 在还有错误的文件里不套警告带的改法（“没用到、改名 `_x`”“不用 `.!`”是照残缺的程序推的：用到它的那条语句没解析出来）；错误改完的下一遍再套。
  类型声明（用例 `sema/other_languages8.bsl`）：`struct Name { … }`（`class`、`enum`、`union`、`interface` 同样）照 `const Name = struct { … };` 接着解析，
  改法把整个声明换一遍；字段的 `;`、`int x;` / `x i32`、接收者 `self` / `&self` / `&mut self`（`self: Self` / `*const Self` / `*Self`）、
  `static` / `private` / `public`（`pub` 前后、类型里都认）、`type Id = i32;`、`{ .w = 1 }` 都带改法；`Size(1, 2)`、`Size{ 1, 2 }` 个数和字段对得上时
  说出配上字段名的写法并带改法；`typedef`、`impl`、`#define` / `#ifdef`（跳过这一行，不吃掉下一条声明）只说这里怎么写。
  别的语言的类型名和 `null` / `true` / `false` 的别名（`int`、`string`、`None`、`True`……，`spelling.elsewhere` 的前 `elsewhere_same` 项）换过去意思不变，
  改法是确定的（`basalt fix` 直接套）；`this`、`print` 要看上下文，仍是猜测。
  语句（用例 `sema/other_languages9.bsl`）：`++i;` / `--i;`、`pass;`、`unless (…) { … }` / `until (…) { … }`、`x!` / `x!!`（`x.!`）、
  数字的类型后缀（`1.5f`、`10L`，词法报、带改法）、`io.println("%d and %s", n, s)` / `io.print("{} items", n)`（占位和值对得上就改成 `$"…{n}…"`）都带改法；
  `delete p;`、`lambda x: …`、`a // 2;`（`//` 以后是注释；这种不自动补分号）、`for k, v in m`（哈希表说 `e.key` / `e.value`，别的说下标从第二个序列来；
  捕获对不上序列时体照占位的类型查，不连带报没有这个名字）只说这里怎么写。
  类型（用例 `sema/other_languages10.bsl`）：写在后面的 `T*`（`void*` 是 `*anyopaque`）、`T?`、`T[5]`、`T[]`，Rust 的 `&T` / `&mut T` / `&str` / `&[T]`、`*mut T`、`[T; 3]`，
  C 的 `const T*`，`Fn(i32) -> i32`，参数前的 `mut` / `const` 都带改法；`Option(T)`、`Vec(T)`、`Map(K, V)`、`HashSet(T)`、`Span(T)`（尖括号先换成圆括号）
  说这里的写法并整个换掉（`spelling.types_elsewhere`），`Box`、`Result`、`any` 只说；`T&`、`unsigned int`、`T...`、Go 的 `map[K]V` 只说。
  补 import 时这个模块已经有一条点名的 import，名字并进它的花括号里；`basalt fix` 一次调用最多改 8 遍（`Map<string, int>` 要五六遍）。
  错误处理和可空（用例 `sema/other_languages11.bsl`）：`Ok(x)` / `Some(x)` 说“没有要包的，值直接给”并换成 `x`，`Err(…)` 说 `return error.name;`；
  在 `?T` / `!T` 上调 `unwrap()` / `expect()` 换成 `.!`，`unwrap_or(d)` / `orElse(d)` / `value_or(d)` 换成 `x ?? d` / `f() catch d`（夹在别的式子中间时套括号），
  `is_some()` / `is_none()` 换成和 `null` 比，`!T` 上的 `is_ok()` 只说（`calls.unwrap_elsewhere`）；`if (v)` / `if (!v)`（v 可空）换成 `v != null` / `v == null`，
  `v or d` / `v || d` 换成 `??` / `catch`（右边不再连带报“要 bool”）；`if let Some(v) = f() { … }`、`if (const v = f()) { … }`、`while let …` 换成 `(f()) |v|`；
  反引号的模板串 `` `x ${s}` `` 换成 `$"x {s}"`；函数没写返回类型、体里又没有 `return 值;` 的补 `void`；JS 的 `import a from "m"` / `import { a } from "m"` 整条跳过只说一句，
  `use` / `package` / `module` / `namespace` 只说。
  类型和调用（用例 `sema/other_languages12.bsl`）：方法里的 `this` 换成 `self`，直接写的字段名补 `self.`（没有接收者的函数里只说，`exprs.through_receiver`）；
  `Color::red` 照 `.` 接着解析并带改法；`let mut x` 两个词一起换成 `var`；`not(x)` 换成 `!(x)`；`constructor(…)`、`struct extends Base` / `class Q : Base` / `class Q(Base)`（没有继承：
  放进字段里，体照常解析）、命名参数 `f(y = 2)` / `f(y: 2)`、变参 `xs: ...T` / `*args` / `**kw`、`typeof(x)` / `type(x)`、`x.to_i32()`、`x is 3` 只说。
  库函数和运算符（用例 `sema/other_languages13.bsl`）：函数名当值交给不是函数类型的地方（`List(i32).init(mem.c_allocator)`）说“调用它”，不带参数的补 `()`；
  `sum(xs)` / `sort(&xs)` 换成方法；`parseInt` / `atoi` / `int("12")` / `Integer.parseInt` 说 `fmt.parse_int`，`x.floor()` 说 `#floor(x)`，`std.io.println` 说按 import 的名字用；
  `a, b = b, a`、`const a = 1, b = 2`、`>>>`、`<=>`、`a ?: b`、`a.?`、`**=` / `??=`、`=+`、一元的 `+` 只说。
  注释和块（用例 `sema/other_languages14.bsl`）：`/* … */` 整段当注释跳过，独占几行的、行尾的换成 `// …`（`/** … */` 换成 `///`）；行首的 `# 注释` 换成 `//`；
  `break outer;` / `continue outer;` 补冒号；`async fn` 去掉 `async`、函数照常解析；`Color(1)`（枚举）换成 `1 as Color`；函数体最后一句是个值、类型和返回类型对得上
  （Rust 的写法）说“要写 return”并补上，不再连带报“走到末尾没有 return”；`if x:`、`goto`、`await f()`、`go f()` 只说。
  容器和文本（用例 `sema/other_languages15.bsl`）：把元素放在 `items` 里的类型（List）上没有、切片上有的方法（`xs.contains(1)`、`xs.sort()`、`xs.indexOf(1)`）
  说写在 `.items` 上并补上，`xs.first()` / `xs.get(0)` 说下标的写法；映射的 `keys()` / `values()` / `iterator()` 说 `for e in m`，`getOrDefault` 说 `m.get(key) ?? other`；
  `s[0] == "a"`、`const c: u8 = "x"` 换成单引号；`s * 3` 说 `s.repeat(a, n)`，`"%d items" % n` 说 `$"…"`。
  续（用例 `sema/other_languages16.bsl`）：`xs.map(…)` / `xs.reduce(…)`（List）说链式的写法 `seq.items(xs)…`，排在“最像的名字”前面（原来说 did you mean 'cap'）；
  `xs[^1]`（List）说下标写在 `.items` 上（原来说“^n 只在下标里”）；映射的下标除了 `.get(key)` 也说 `.put(a, key, value)`；`s.find("b")` 说它要编译好的正则、找文本用 `index_of` / `contains`。
  声明的写法（用例 `sema/other_languages17.bsl`）：`const Box<T> = struct { … }` / `struct<T>`（类型参数像函数的参数，写在名字后面的括号里）、
  `Result<T, E>`（`!T`）、`Option<T>`（`?T`）、`trait` / `protocol Shape { … }`（当 `interface` 接着解析，带改法）、`const P = class { … }`（当 `struct`，带改法）、
  `func(x: i32) i32 { … }` 当值（lambda）、`fn f() throws void`（`!void`）、`@import("std")`、`id<i32>(1)`（类型实参是普通的实参，带改法；原来说“比较不能连着写”）、
  `xs: [i32]`（`[]i32`）、`p with { .x = 2 }`、`for (i, x) in xs.enumerate()`（下标是并排的第二个序列）、`unsafe { … }`（里面的照常解析，带改法）、
  函数里的 `static var`（说一句、`var` 照常解析，带改法）、`x: auto`（不写类型）。
  语句和库函数（用例 `sema/other_languages18.bsl`）：Rust 的宏 `println!(…)` / `vec![…]` / `assert!(…)`（没有宏，按名字说这里怎么写；原来说“错误集删了”）、
  `assert x;`、`del x;`（原来说“声明把名字写在前面”）、`sleep` / `rand` / `strcmp`（`thread.sleep(.from_ms(5))`、`random.Random.init(io.random_seed())`、`==` 和 `mem.less`）、
  切片 / 指针当条件（`xs.len != 0`、`?*T` 和 `!= null`）、`x in xs`（List：写 `xs.items`，带改法）。
  内建和 main（用例 `sema/other_languages19.bsl`）：不认识的 `#名字` 先看是不是只差大小写、下划线或者拼写相近的内建（`#sizeof`、`#bitCast`、`#embed`、`#sqr`），
  再看是不是别的语言里的内建（Zig 的 `@intCast` / `@enumFromInt` / `@truncate` / `@typeInfo` / `@addWithOverflow`、C 的 `assert` / `memcpy` / `__LINE__`、预处理的 `#define` 这些），说这里怎么写；
  `main` 写了参数的说命令行是 `process.args(a)`，返回别的整数的说退出码是 `u8`。
  类型的最大 / 最小值和无穷大（用例 `sema/other_languages20.bsl`）：`INT_MAX` / `SIZE_MAX` / `FLT_MAX`、`i32.max` / `u64.MAX` / `u64.max_value`、`math.maxInt(u8)`、`#max_value`
  说 `num.max_of(T)` / `num.min_of(T)`，`INFINITY` / `NaN` / `f64.infinity` 说 `math.inf` / `math.nan`（`spelling.limit_elsewhere`）；
  模块里没有、拼写也不像哪个导出的名字，但有同名的内建时说“it's the builtin '#max(…)'”（`math.max`、`math.sqrt`）。
  函数名写在不是函数类型的地方（用例 `sema/fn_as_argument.bsl`）：它返回的正是这里要的说忘了调它，不是就说这里要什么类型（多半实参的次序、个数不对）。
  漏了 import 的名字（用例 `sema/import_missing_name.bsl`、`sema/import_alias.bsl`）：这个文件已经点名 import 的模块也导出它的，说“the module 'ui.dom' exports it”，
  改法是把名字并进那条 import 的花括号（分几行写的接在最后一个名字后面）；已经 import 了、只是起了别名的说这里叫什么；
  还没 import 的模块导出的，报错后面挂一条备注指到那个声明（同一个包里指声明它的文件，别的包指它的 `index.bsl`；三个以上的模块都有的名字不说）
  （`spelling.missing_import`、`exported_by`）。
  把模块里的函数当成方法调（用例 `sema/function_not_method.bsl`）：`io.blocking().read_file(a, path)`——接收者上没有这个方法，
  但这个文件 import 的模块里（或者点名 import 的、这个文件自己的）有同名的函数、第一个参数正是这个类型，说“'io.read_file' is a function, not a method”
  和怎么调（值写在第一个实参）；接口类型和普通类型都说（`spelling.function_not_method`）。
  要名字的地方写了关键字（用例 `syntax/keyword_as_name.bsl`）：变量、函数叫 `defer`——说它是关键字、带上反引号就是名字（`` `defer` ``），带改法；字段、枚举和联合的成员可以直接叫 `error`、`if`（见 syntax.md 第 1.1 节）；
  `const Self = …` 单独说 Self 不能声明。名字没读出来的声明不再连带报 S019。
  遮住模块里的名字（S003）挂一条备注指到被遮的那个（函数、类型、别的声明，import 进来的指到那条 import）。
  用 `==` 比不了的（用例 `sema/compare_hints.bsl`）：接口的值说它没有相等、比旁边留的 id；切片、数组说按内容比是 `xs.eql(ys)`。
  import 够不着的模块（用例 `sema/import_unexported.bsl`）：`import std.core.collections.slice`——文件夹里有这个文件、它的 index.bsl 没导出，
  说“文件在、别的包只看得见 index.bsl 导出的”，包最上面的 index.bsl 转出了它就说从哪 import（`std.core.slice`）；
  `import std.io.fs.index` 说文件夹的 index.bsl 就是文件夹自己（`resolve.unexported_module`）。
  import 的名字写差了一点（用例 `sema/import_near.bsl`）：`import std.cor.mem` 说最像的包（`std.core`）；`import std.fs` 说它是哪个包转出的模块
  （`std.io.fs`；只看各包 index.bsl 里 pub import 的那几行，不为一句提示把包都装进来：`load.std_package_hint`）；
  `import std.core.collection.list` 说最像的那个转出的模块（`collections`）；`import std.core.collections.lst` 说文件夹里名字最像的文件（`list.bsl`）、连同它为什么够不着。
  要接口的值、给了东西本身（用例 `sema/interface_value_hints.bsl`）：`const s: Shape = c` 说接口值指着那个东西、要显式写 `&c as Shape`；
  给了指针的说写 `as`；不满足接口的把差在哪接在后面（没有哪个方法）。`try f() catch 0` 说 try 已经把错误交出去了、两个留一个，改法是去掉 try。
  猜的方法名（用例 `sema/near_misses3.bsl`）：多了、少了开头或结尾几个词的也提（`last_index_of_byte` → `last_index_of`、`trim_whitespace` → `trim`，`std.core.text` 的 `Nearest`）。
  **S118**（警告，自己定的）：普通字符串里写了 `{名字}`（`{s.name}`、`{x:.2}` 也算）、名字又是这里的局部变量——多半忘了 `$`，改法是补上；报了的名字算用过（不然“没用到、改名 `_n`”的改法和它撞）。
  **S120**（警告，自己定的）：`counts.get(w) ?? 0 + 1`——`??` 比 `+` 松，1 只加在默认值上，原来有的不变，数单词的第一版都这么写错。
  只报 `0 +`、`0 -`、`1 *` 这种单看没意义的（`life ?? 0.3 + 0.1 * slow` 是真要算一个默认值），自己加了括号的不报；改法是 `(counts.get(w) ?? 0) + 1`。
  提示里教的写法都有用例保证编得过。
  **S123**（警告，自己定的，2026-12-28）：`a - b << n`、`1 << n + 1`——加减比移位先算（和 C 一样），十有八九不是想的那样；clang 默认也警告。
  **S124**（警告，自己定的，2026-12-28）：`f.ip += self.wide(f)`——先读左边（求值从左到右），`wide` 自己改的 `f.ip` 被后面的写回盖掉。只在右边调的函数（往下几层）经同一个指针改了同一个字段时说。写小解释器时踩的。
  写 zstd 压缩时自己就栽在 `off - (1 as u32) << o` 上：每个偏移的低几位都没了，不报错、解出来差几个字。改法照现在的意思加上括号。
  **S125**（警告，自己定的，2026-12-29）：写了却不起作用的——赋给自己、两边写得一模一样、无符号数和 0 比大小。小数不说（`x != x` 是在看它是不是 NaN），泛型里不说（换个 T 就不一样了）；
  **S103** 也管只写不读的局部变量：扫了一遍自己的仓库，短片里一处改了拷贝没人用、ORM 一条测试记了 `failed` 没断言，selfhost、std、界面库没有误报。
- **别的语言的写法**（2026-12-23，自己定的；同 rustc 对 `&&` / `let` / `->` 的做法）：认得出来的说这里怎么写，不报泛泛的 `expected ';'`。
  分两种：**照对的写法接着解析**的——`&&` / `||`（`and` / `or`）、`elif` / `elsif` / `elseif`（`else if`）、`fn f() -> T`（返回类型直接跟在 `)` 后面）、
  `function` / `func` / `def` / `fun 名字(…)`（`fn`）、`let x = …` / `x := …` / `int x = …` / `Point p;`（`const` / `var 名字: 类型`）、
  switch 里的 `default:`（`else =>`）、`===` / `!==`、参数写成 `int a`（C）或 `a i32`（Go）、字面量里的 `P{ x: 1 }` / `P{ x = 1 }`（`.x = 1`）、
  顶层的 `public`（`pub`）和 `private` / `static` / `internal`（不用写）——只报这一句，名字、函数照样声明出来，后面用到它们不再连带报 unknown name；
  **解析不下去**的——`i++` / `i--`（`i += 1`）、`a ? b : c`（`if (a) b else c`）、`not x`（`!x`）、`new T()`、`throw` / `raise`、`case 1:`、
  顶层的 `class` / `struct Name { … }`、`int add(int a) { … }`、`using` / `#include` / `import "文件"`、`Color::red`、`var x i32`、`(i32)x`、
  `1 if c else 2`、`(a: i32) => …`、`f"…"`、`loop { … }`——只报这一句（语法分析器的 `foreign`）；`try { … } catch (e) { … }` 整段跳过、说 `try` 写在每个调用前面。检查器这边：别的语言的类型名和字面量在 did you mean 里直接给出这里的叫法
  （`int` → `i32`、`string` → `[]const u8`、`double` → `f64`、`nil` / `None` / `nullptr` → `null`、`True` → `true`、`this` → `self`、`println` / `printf` → `io.println`，`sema/phrasebook.bsl` 的 `elsewhere`）；
  `a <> b` 说不等于是 `!=`；`"a" + "b"` 说文本不用 `+` 拼。数、切片、数组、字符串上别的语言里是方法、这里是另一种写法的说这里怎么写
  （`spelling.written_here`）：`s.length()`（字段 `len`，带改法）、`isEmpty()`（`xs.len == 0`）、`first()` / `last()` / `charAt(i)`（`xs[0]`、`xs[^1]`、`xs[i]`）、
  `substring(a, b)`（`xs[a..b]`）、`toString()`（放进 `$"…"`）、`push(x)`（切片长度是定的，用 List）、`forEach`（`for x in xs`）、`toInt()`（`fmt.parse_int`）。
  Python、JS、Rust、Go、C、C#、C++、Java、Zig 的一千来个常用方法名（字符串、切片、列表、表、集合、数、可空、时间）、八百多个自由函数和标准库
  函数（`json.dumps`、`Math.max`、`File.ReadAllText`、`printf`）和值（`sys.argv`、`Environment.NewLine`）由 `tools/check/names.py` 整表试，
  一个“什么也没说”的都不留（2027-01-01，头一回量出方法 298 个、函数 284 个）：这里有一样的方法就在它上面写 `@also_called`，
  另一种写法的写进 `phrasebook.bsl`，整条路径的写进 `foreign_library.bsl`（一行一条，能写成一个式子的带改法）。
  `match (x) { … }` 照 `switch` 接着解析（带改法）、`(1, 2)` 照 `.{ 1, 2 }` 接着解析（带改法）、`[false; 8]`（Rust）改成 `#splat(false)`——`const` / `var` 没写类型的写全 `#splat([8]bool, false)`，套着的合成一条、
  `[(1, 2), (3, 4)]` 和 `[[1, 2], [3, 4]]` 改成 `[_][2]i32{ .{ 1, 2 }, … }`、`= []` 改成 `&.{}`、`"""…"""` 改成一行一个 `\\`（去掉公共的缩进）、`'hello'` 带换成双引号的改法（词法报过的记号语法分析器不再多报一句）。
  **没 import 就用的**（`spelling.missing_import`）：`io.println(…)` 报 `unknown name 'io': the module 'std.io' isn't imported here`，
  `List(i32)` 报在哪个模块，都带补上那条 import 的改法（插在第一条 import 前面；一条也没有时在开头的注释后面、和后面的声明隔一行；
  第一条写成一处替换、不写成同一位置的插入加替换：各个编辑器套用的先后不一样；一次补几条时 `basalt fix` 头一遍套一条、下一遍别的插在它前面，同一条只补一次）；表是 `std_modules` / `std_names`，路径在不在有测试核对。带参数的类型名不认识（`Mapp(i32)`）说 unknown type、给最像的，不再只说“这里要一个类型”。
  `xs[0]` 而 xs 是 List：说元素在 `.items` 里（带改法）；HashMap 上用下标说 `.get(key)`；`p.size` 而 size 是只收接收者的方法：带补 `()` 的改法；
  `T.init()` 没有这个函数、字段都有默认值：说写 `T{}`。
  用例 `sema/other_languages.bsl`、`other_languages2.bsl`、`other_languages3.bsl`、`other_languages4.bsl`。
  换一下记号就对的都带改法（`&&` → `and`、`elif` → `else if`、`function` → `fn`、去掉 `->`、`let x` → `const x`、`x := …` → `const x = …`、
  `int x` → `var x: int`、`default:` → `else =>`、`i++` → `i += 1`、`not x` → `!x`、`throw` → `return`、`===` → `==`、`int a` → `a: int`、
  `x: 1` → `.x = 1`、`public` → `pub`、去掉 `static`、`::` → `.`、`var x i32` 补冒号）：编辑器里一键改，`basalt fix` 直接套用。
- **条件里报过错，两支照样查**（2026-12-23）：`if` / 取值的 `if` / `and`、`or` 的条件编译期就知道时只查走得到的那支；条件里出过错的不算知道
  （出错的式子留下的占位值是 `false`，以前照它跳过 then 那支，那里面的错一条也不报、改好条件才冒出来；`Body.known_choice`）。
- **语法上坏掉的语句里检查器不再报**（2026-12-23，自己定的）：语法分析器记下每条没解析对的语句 / 成员 / switch 分支的范围（`Module.broken`），
  检查器落在这些范围里的诊断不记——那里的 unknown name、类型对不上多半是连带的（`throw error.bad;` 以前多报一条 unknown name 'throw'）；
  旁边的语句照常查。类型的成员、switch 的分支出错以后的恢复停在这一层的逗号（以前一个字段写错，后面的字段连同整个方法都被跳过）。用例 `sema/broken_statements.bsl`。
- **写错一处只报一条**（2026-12-25，自己定的；量法 `tools/check/one_mistake.py`：每次在一个文件里只改错一个名字、漏一个参数或者一个符号，数报了几条）。
  界面库上改错 600 次：只报一条的 70% → 91%，十条以上的 16 次 → 0，最多的一次 118 条 → 9 条；只算漏一个符号的 55% → 95%（最多 293 条 → 6 条）。做法：
  - 括号配不上时先按缩进找出漏在哪、多在哪，补好再解析（`syntax/balance.bsl`，规矩写在文件开头）：报“expected '}', found 'pub': the '{' on line 79 isn't closed”，
    后面的函数照常解析、照常查。配得上的文件不经过它；缩进乱得要补三处以上的不猜，照原来的读。补右括号、去掉多的都带改法，算猜的
    （编辑器里给人挑，`basalt fix` 要 `--guesses` 才套；漏的分号照旧自己补）。
  - 错在套了几层的括号里时，跳到这一句自己的末尾（从这一句的开头数层数），不停在里层的 `}` 上。
  - 漏了行末的分号、列表里的逗号（参数、实参、字段、枚举成员、switch 的分支、import 的名字）：报一句、当它有，接着读。
  - 连带的不报（`World.settle_diags`）：说的类型里有已经报过错的；找不到的名字的声明就在读不懂的那句里；指不到的 import 后面用到它的地方；
    一支报过错的 `if` 另一支说缺类型；有一项写错的 `switch` 说没处理完。只有连带的、起因没报出来时留着。
  - 同一个文件里说法一模一样的（一个名字没 import、用了十几处），命令行和 MCP 只印第一条，后面写“the same on lines 161, 165 and 9 more”；编辑器里每处照样标。
- **颜色**（2026-12-25，自己定的）：标准错误接着终端时诊断上色（位置和说明加粗、错误红、警告紫、附注青、`^` 绿，同 clang / rustc），测试结果的 `ok` 绿、`FAIL` 红；
  管道、文件里没有。`--color=always|never` 写明，`NO_COLOR` 有值就不要，`CLICOLOR_FORCE` 不是终端也要。小客户端定一次、经环境变量 `BASALT_COLOR` 告诉常驻进程和测试程序
  （`selfhost/driver/colors.bsl`）；程序自己用的是标准库的 `io.is_terminal`、`io.use_colors`（Windows 的老控制台顺便打开转义序列）。
- **机器读的格式**（第十二批做了）：`run` / `build` / `test` / `bench` / `fuzz` 加 `--format=json`，诊断写成一行一个对象（stderr）：
  `severity`、`code`（有的话）、`file`、`line` / `col`、`end_line` / `end_col`（从 1 数，列按码点、同文字的；end 是结尾的后一列）、`message`、
  `notes`（同样的对象）、`fixes`（`title` 和 `edits`：位置加换上的 `text`，就是 `basalt fix` 和 LSP 快速修复用的那份；猜的带 `"guess": true`）。给 CI 和别的工具读（编辑器走 LSP）；
  构建自己的报错（没有这个文件、链接失败、`--deny-warnings`……）也是同样的对象，`file` 是 `null`。程序自己的输出、测试的结果照旧是文字。
  自己定的：编译器里不带位置的报错都走 `report(流) << …`（`syntax/source.h`），按格式写成 `error: …` 或一行 JSON，所以 JSON 的输出里不会混进别的行。
- **生成的 C 编不过**：是编译器的 bug，不是用户的错——报"内部错误"，附上生成的 `.c` 的路径和 clang 的原话，请求报告。

警告：

| 警告（编号，`"warnings"` 里的种类） | 故意这样时怎么写 |
|---|---|
| 没用到的局部变量、参数（S103，`unused`） | `_ = x;`；参数名前加 `_`（`_ctx`） |
| 没写 `pub` 的函数、常量、变量，这个文件里没有一处用它（S126，`unused`，2026-12-29 自己定的） | 删掉；给别的文件用的写 `pub` |
| 局部变量只写、没人读（也是 S103，2026-12-29 自己定的） | 多半是改了一份拷贝：要改原来的取指针（`const w = &q;`、`for *q in ps`） |
| 没用到的 import（S102，`unused_import`） | 删掉（编辑器一键删） |
| 走不到的代码（S104，`unreachable`） | — |
| 用了 `@deprecated` 的声明（S105，`deprecated`） | 换成它说的那个 |
| 新取得的资源没有释放（S106，`deinit`） | 显式释放或交给其他使用者 |
| 命名不合约定（S107，`naming`，syntax.md 第 1.1 节） | 照 C 起名的写 `@allow(.naming)`；整个包都这样就在包里关掉这一种 |
| 函数的返回值没用（S101，`unused_result`） | `_ = f();` |
| 几个线程同时用一块 `Arena`（S121，`shared_arena`，safety.md 第 2.2 节） | 每个线程自己 `var own = mem.Arena.init(heap.gpa());`，或者交 `heap.gpa()` |
| 加减紧挨着移位、没写括号（S123，`style`，2026-12-28 自己定的） | 照想的意思写上括号 |
| `x.f += g(x)`、`g` 自己也改了 `x.f`（S124，2026-12-28 自己定的） | 先把调用的结果放进 `const`，再加 |
| 赋给自己、两边是同一段（`a.w == a.w`、`hi - hi`）、和类型的头尾比大小（无符号的 `i >= 0`）（S125，`style`，2026-12-29 自己定的） | 另一边换成该写的；倒着数写 `while (i > 0) { i -= 1; … }`、`seq.range_down(0, n)` |
| 一样东西放两回（S128，`deinit`，2026-12-30 自己定的）：`errdefer lib.deinit()` 以后 `lib` 放进了 `d`，又 `errdefer d.deinit()`，而它里面也放 `lib`——后面一出错两条都做 | 拿到手就放进 `d`（别的字段先空着），只留 `errdefer d.deinit()` 那一条 |
| 每条路都先调到自己，一调就停不下来（S129，`recursion`，2026-12-30 自己定的）：包一层的方法里那句写成了自己、`operator==` 里又写 `a == b` | 改成本来要调的那个；真要递归的先写出口 |
| 存进容器的地址活不过容器（S130，`dangling`，2026-12-30 自己定的，safety.md 第 2.2 节）：循环里 `columns.push(.{ .value = \|r\| => r[i] })`、`words.push(buf[0..n])` | 存一份（`mem.dupe`）、把值装进 lambda（`#fn_box(a, [i] …)`）、用 `mem.create` 造 |
| 写了 `= undefined`、没赋过值就读（S131，`unset`，2027-01-01 自己定的）：`var sum: i32 = undefined; for x in xs { sum += x; }`；只说肯定的——每条路上都还没赋过。取过地址、改过一部分的当赋过了，上一圈赋的也算（`if (i != 0) use(last); last = x;` 不报） | 声明时就给初值，或者把赋值挪到读的前面 |
| 放掉以后又用、放两次、放的不是要来的那一段（S132，`freed`，2027-01-02 自己定的，safety.md 第 2.4 节）：`mem.free(a, t); return t[0];`、`defer mem.free(a, t); … mem.free(a, t);`、`mem.free(a, s.dupe(a).trim())`；只说肯定的——每条路上都放掉了 | 用完再放；只留 `defer` 那一处；整段起个名字，放那个名字 |
| 写进去的没推出去就离开了（S133，`unfinished`，2027-01-02 自己定的，safety.md 第 2.6 节）：`var out = f.writer(fs, &room); … try out.print(…); return;`——缓冲里剩的那截没进文件 | 最后 `try out.flush();`（压缩包、表格这类是 `finish()`），或者声明后面 `defer out.flush() catch {};` |
| 列表长了还拿着旧的指针（S130，`dangling`，2027-01-02 自己定的，safety.md 第 2.4 节）：`const p = &xs.items[0]; xs.push(x); p.n = 1;`、`for *x in xs.items { xs.push(…); x.n = 1; }`、`const v = m.get_ptr(k); m.put(a, k2, 1); v.* += 1;`；正走着的列表往外拿、表往里放往外拿：`for x, i in xs.items, [0..) { xs.remove(i); }` | 长完再取一遍；先 `ensure_capacity` 留好地方；`xs.retain(\|x\| => …)`，或者倒着按下标走 |
| 带填充的结构体当字节读（S127，`padding`，2026-12-29 自己定的）：`crc32(mem.as_bytes(&header))`、写进文件、比较时，为对齐空出来的几个字节也在里面，没人写过、每次跑都不一样；读进来的（`f.read_exact(mem.as_bytes(&h))`）不报 | 给那几个字节起个名字：`pad: u32 = 0`；字段换个次序；或者 `@layout(.packed)` |
| 局部变量有 1 MB 以上，一进函数栈就用完（S122，`big_local`，2026-12-28 自己定的） | `const xs = mem.alloc(a, u64, n);`，或者放到模块级的 `var` |
| 循环里起的线程、任务看着循环变量本身（S119，`loop_capture`，safety.md 第 2.2 节） | 当参数交过去：`g.spawn(\|x: T\| => …, .{x})` |
| 文档注释的块标签不对（S108，`doc`，syntax.md 第 1.2 节） | 改对标签 |
| 离开函数时还有东西没放：中间的 `return`、`try` 跳过了 `x.deinit()`、`f.close(io)`，读到一半出错时列表没人放（S110，`deinit`，safety.md 第 3 节） | 声明后紧跟 `defer` / `errdefer` |
| 从字段、元素、`*p`、载荷、全局变量按值复制出资源（S112，`deinit`） | 用指针，或者 `clone`；拿走用 `mem.replace` |
| 丢掉了新拿到的资源（`_ = f();`、不接返回值，S113，`deinit`） | 接住、放掉 |

- **就地消掉一处警告**（用户 2026-12-10 要的：有的代码只能写成会报警告的样子；写法自己定的，同 Rust 的 `#[allow(…)]`）：
  声明、import、test、字段、局部变量、循环前面写 `@allow(.种类, …)`（种类同上表的名字），它管的那一段代码（连同上面的文档注释）不报这几种；
  上表里有正经写法的先用正经写法。写在函数上管整个函数体；种类写错是错误 S025。LSP 给每条警告配一个快速修复“在这里加 `@allow(.种类)`”。
  自己定的：只管警告，错误消不掉；不做按行的注释开关（`// basalt-ignore`），属性挂在语法树上，范围清楚，改名、格式化都跟着走。

- 警告不挡本地的 `basalt run` / `basalt test`；CI 和发布构建加 `--deny-warnings`，警告当错误。
- 自己定的细节：S101 只管调用的返回值，别的没用的值（`a + 1;`）仍是错误 S002、丢掉的错误联合也是错误；一个函数里有错误时不报它的 S103 / S106
  （出错的表达式里用到的变量没记上，报了是连着的假警告）；
  S106 看的是整个当值交出去（赋给别的、当实参、返回、放进结构体）或者调过 `x.deinit(…)`；S107 不查 C 的名字（`extern`）和不是 ASCII 的名字，
  错误名字只在第一次出现的地方报。
- `package.jsonc` 的 `"warnings"` 能按种类改：`{ "unused": "error", "naming": "off" }`（级别是 `"warn"` / `"error"` / `"off"`，种类见上表；`@allow` 消掉的不再按这里升成错误）；只管这个包自己的代码；外部包（`"url"` 依赖）里的警告不显示，本地 `"path"` 的包照报。
- `basalt explain S106`：打出编号的说明和例子。

### 4.6 按跑出来的计数优化（PGO）

自己定的（2026-12-13，用户问“分支预测这些优化手段有没有、没有的话适当加上并适当使用”）：同 clang 的 `-fprofile-generate` / `-fprofile-use`（IR 层的 PGO），两步走：

```
basalt build app.bsl --release --pgo-gen               # 插计数；程序退出时写 <out-dir>/pgo/<名字>-<进程号>.profraw
./app …                                                 # 在典型的负载上跑几次（每次一个 profraw）
basalt build app.bsl --release --pgo-use=basalt-out/pgo # 文件夹里的 profraw 合并成 merged.profdata，按它排冷热
```

- 插计数和用数据都在**优化以前、同一份没优化的 IR** 上做（中间层 `bs_llvm_pgo_generate` / `bs_llvm_pgo_use`，同 clang 放在管线前面的做法）：
  函数的名字和 CFG 的校验和两次对得上；改过的函数对不上就不用它的数据（LLVM 报警告），别的照用。
- 用了数据的效果：分支的权重（代替 `#likely` / `#branch_hint` 的猜）、函数的冷热（冷的不内联、放进 `.text.unlikely`）、内联和展开按实际的次数；
  ThinLTO 照常（数据跟着 IR 里的 `!prof` 进链接时的那一半）。
- `--pgo-use=` 收 `.profdata`、一个 `.profraw` 或者放 `.profraw` 的文件夹；合并在进程里做（同 `llvm-profdata merge`，和覆盖率的报告共用 `merge_profiles`）。
  `.profdata` 的内容进目标文件缓存的 salt：换了数据重新编，没换照旧命中。
- 和 `--coverage` 一样是 profile 运行时的计数，两个不一起开；`--profile`（Tracy）是另一回事。
- 文本管线的 `pgo-instr-use` 只能经全局的命令行选项给文件名，常驻进程里几个构建同时跑会串，所以中间层按文件名直接建 pass。
- 编译器自己：`build.ps1 -Pgo` / `build.sh --pgo` 插计数编一个、在训练负载上跑（查 selfhost、sema 的用例、release 编一遍 selfhost）、按数据编正式的 basalt-core。
  2026-12-13 量过（Windows，五次的中位数）：`check selfhost` 871 → 813 ms、sema 的用例 794 → 757 ms（时间里有起进程、载 LLVM 这些不变的部分）；
  多花一分多钟，所以只在打发布的包、换种子以前用，日常的构建不用（自己定的）。

### 4.7 编成库给 C 用（`--shared` / `--static`，2026-12-29，自己定的）

`basalt build shapes.bsl --shared`（或者 `-o shapes.dll` / `-o libshapes.so`，看名字就知道要什么）把入口文件和它用到的里面的 `export fn`、`@export("名字")` 的变量编成一个动态库；
`--static` 收成静态库 `libshapes.a`。不要 `main`；一个 `export` 也没有的报错。旁边放：

| 文件 | 是什么 |
|---|---|
| `shapes.h` | 给 C / C++ 的头文件：函数、变量和它们用到的类型，文档注释跟过来。没变的不重写（用它的 C 不用重编） |
| `shapes.lib` | Windows 的导入库，MSVC 和 mingw 都认 |
| `shapes.pdb` | 调试信息（Linux 的在 `.so` 里，macOS 的在 `.dSYM`） |

- **头文件里的类型**：`pub` 的结构体照字段写全；只有指针指着、不是 `pub` 的，或者里面有 C 那边没法用的（列表、分配器）只前置声明，C 那边拿着指针当句柄
  （2027-01-01 起看 `pub`：不想给外面看里面就不写 `pub`）。枚举写成它的整数类型加一串常量
  （`typedef int32_t Kind; enum { Kind_circle = 0, … }`：C 的 `enum` 多大由编译器定，对不上）；`[]const u8` 是 `bs_slice_const_u8`（`ptr`、`len`），`?i32` 是 `bs_opt_i32`（`value`、`has`），`[*:0]const u8` 是 `const char *`。
  签名里有说不出来的那个函数不写进头文件，留一句注释说为什么，照样露出来。错误不过边界（用户 2026-12-16 定）：`export fn` 返回 `!T` 报 S030。
- **露出去的只有程序自己的**：标准库、运行时的 `bs_…` 藏在里面，一个进程里装两个 basalt 写的库各用各的，不串。
- **插件**（2026-12-31）：一个文件一个插件、都 `export fn plugin()`，放在同一个文件夹里也行——编其中一个时，只是因为同文件夹才读进来的那些不导出；
  两个都有人要的同名才是重名（S003）。两边都是 basalt 写的时候，说好的接口是一个两边都 import 的结构体（函数指针、`io.Writer`、切片都能直接过，都是同一版编译器编的），
  带上版本号和 `#size_of` 让主程序核对。装：`std.sys.Library.open(路径)`、`symbol`，挑文件看 `Library.suffix`。换新的不用停程序：先把文件拷一份再装那份拷贝（Windows 上装着的文件不让覆盖），
  旧的 `deinit` 以后从它里面取的指针都不能再用。
- **在别人的进程里**：装进来时只备好自己要的（哈希的种子），不装崩溃处理、不动控制台。`panic` 照旧打出原因、结束整个进程。库给出去的内存由库来放（再导出一个 `…_free`）。
- 动态库链 C 运行时（和装它的程序共用一份系统的）；链静态库的程序另要几个系统库，编完会说（Windows：`-lsynchronization -lws2_32 -lcrypt32 -lntdll`）。静态库里是真的目标文件，不走 ThinLTO。
- wasm 没有这一套：一个模块本来就把 `export fn` 都露出去，`--shared` 就是照平常编；`--static` 报错（那边整个模块一次链完，C 的部分登记在 `"sources"` 里）。
- 交叉编译照旧加 `--target=`。实现：`selfhost/cinterop/cheader.bsl`（头文件，和给包里的 C 源文件的是同一份），`selfhost/driver/build/library.bsl`（测试），`llvm/emit.bsl` 的 `library_start`、`expose`。

### 4.8 给人双击打开的程序（`"app"`，2027-01-01，自己定的）

根包的 `package.jsonc` 里写：

```jsonc
"app": { "window": true, "icon": "app.ico" }
```

- `window`：窗口程序——双击打开时不带控制台的黑窗口（PE 头里的子系统是 2）。这样的程序打印的字没有地方显示，所以**只管 `--release`**，
  平时编的、`basalt run` 的照旧看得见打印（同 Rust 里常写的 `cfg_attr(not(debug_assertions), windows_subsystem = "windows")`）。
- `icon`：资源管理器、任务栏上的图标，`.ico` 文件（里面几种大小都装进去）。
- 出了错不会一声不响就没了：panic、崩溃、`main` 交出了错误，标准错误又没有地方去的时候，整份报告存成临时文件夹里的 `<程序名>-crash.txt`，
  再弹一个框说出了什么事、在哪一行、报告存在哪（`std/diag/runtime/last_words.bsl`；不只是 `window` 的程序，没有终端的都是这样）。
  `BASALT_CRASH_BOX=0` 只存不弹。`tools/check/crash_box.py` 在一个看不见的桌面上起它、读框里的字。

两样都在链接以后往文件里添（`selfhost/link/dress.bsl`），自己的链接器、lld 链的都一样。别的系统上不管它：Linux 的图标在 `.desktop` 文件里，macOS 的在应用包里。

## 5. 工具链

各命令按实际工作选择组件。默认的 `check`、格式化和编辑器语义分析能在只有编译器和所用标准库的目录中运行。系统动态库和 Windows 启动时预载的 mimalloc 仍随程序提供。

| 操作 | 何时需要额外组件 |
|---|---|
| 纯 Basalt 检查、手写 `extern fn` / `export fn` | 不要求 clang、LLVM 或 C 运行时源码。指定 `--cpu=native` 或 `--time-trace` 时需 LLVM |
| 导入 C 头模块 | 首次真实导入时查找配套 clang 与 libclang，Android 同时需要 NDK 的 sysroot。缺组件报 C001 |
| `build --objects`、`dump llvm` | 目标文件和 IR 需要 LLVM 与适配库，无需链接驱动。`build --objects=目录` 可以只导出函数，由最终链接方提供 `main`。没有 `main` 时不自动引入启动代码、符号化模块或进程级错误名表；函数用到的外部符号（包括运行时检查）仍需最终链接方提供。普通可执行文件构建仍检查入口 |
| 链接程序 | 需 clang 驱动。宿主程序还要运行时源码，裸机用目标自己的启动代码，热补丁复用主程序符号 |
| `debug --exe` | 自研调试器直接读取已有程序的符号，macOS 还用 Xcode debugserver。显式 `--lldb` 单独找 LLDB，有格式化脚本时才导入 |

`tools/check/components.py` 在独立目录和空缓存中逐步提供这些组件，随完整本地 CI 执行。

- 装一份 basalt 就能编（用户 2026-12-08 定的目标）；工具链都打包现成的发布版，不从源码编（用户 2026-12-09 定）：
  - **Windows 只用 llvm-mingw**（用户 2026-12-09 定，唯一的目标，不做 MSVC 目标）：clang、lld、libc++、mingw-w64 的头文件和 UCRT 的导入库，全部能再分发；
    `windows.h`、DirectX、C 标准库的头文件和系统 DLL 的导入库都在里面，不用装 Visual Studio 和 Windows SDK；
  - **Linux**：LLVM 官方发布的包（clang、lld、lldb、compiler-rt，和 Windows 同一个 LLVM 版本，`tools/toolchain/toolchain.sh` 下载校验），链系统的 glibc；
    官方的 lldb 要 Python 3.14 的 libpython，配一份现成的 CPython 3.14（python-build-standalone），同 llvm-mingw 带着 `libpython3.14.dll`；
  - C++ 标准库两边都用 libc++（自己定的：两个平台行为一致）；libclang（读 C 头文件）用和 clang 同一个版本的；
  - 运行时的接口头文件（`basalt_rt.h`）、Tracy、调试器格式化脚本（natvis、lldb、gdb）随 basalt 一起装。
  - LLVM 编的编译器（Windows，`-Llvm` / `-Pgo`）用 mimalloc 换掉整个进程的 ucrt `malloc`（用户 2026-12-13 定换 LLVM 用的分配器；basalt 自己的代码用进程堆，`check` 时量不出差别，自己的工具链编的编译器不预载）：`CMakeLists.txt` 按 v3.7.2 的源码包（钉了 SHA-256）编 `mimalloc.dll`、带上它自己的 `mimalloc-redirect.dll`，`build.ps1` 编 `basalt.exe` 时 `--preload=libmimalloc.dll.a:mi_version` 让它排在导入表的第一个（redirect 只接进程启动时就载上的，晚了不接；lld 按库的成员被拉进来的先后排导入表，`--preload` 在最前面放一个只引用那个符号的小目标文件、紧跟着导入库）。量过：selfhost 不用缓存的 debug 构建墙上 4.1 s → 3.4 s、CPU 少两成；release 档 CPU 少一成（release 档的大头是 lld 进程里的 ThinLTO，那边还没换）。
- **只认 MSVC 的代码**（用户 2026-12-09 定）：有用的库只能用 MSVC 编（只有 `_MSC_VER` 分支、只有 `.vcxproj`、用了 ATL / C++/CX）时，
  fork 一份改成能用 llvm-mingw 编（第 5.1 节）。只给了 MSVC 预编译的 C++ 库的，只用它的 C / COM 接口。
- 和 MSVC 编的东西在同一个进程里（别人的 DLL）：只经 C 接口 / COM 接口交互（这两种的调用约定和虚表布局两边一样）；内存谁分配谁释放，C++ 异常不跨边界。
- 第三方 C / C++ 源码编的时候加 `-fms-extensions`：`__try` / `__except`、`#pragma comment(lib, …)`（lld 先找 `x.lib`、再找 `libx.a`）这些 MSVC 的写法照样能用。

### 5.1 第三方 C / C++ 库：中小的和重要的自己写，大的直接调（用户 2026-12-10 定）

取代 12-09 的“尽量 fork、接进我们的系统”：那时产物是 C，C 库顺手一起编、改几处接上就行；直接出 IR 以后，用 C 库要过一道接缝
（C 的类型和切片、错误、`Allocator`、`Io` 对不上，回调、自带线程池、全局状态和我们的任务池、协程、结构化取消接不顺，用不上 comptime，热重载要放进 `deps`）。所以：

- **自己用 basalt 写**（参考原库，不照抄）：std 底下的、和语言特性（comptime、显式的分配器和 `Io`、错误值、协程）结合紧的、几千到一两万行写得完的。
- **直接调 C**（[syntax.md](syntax.md) 第 17 节）：几万行以上的、安全相关要跟上游修漏洞的（TLS、SQLite）、格式复杂的（字体、图片、音频）、协议跟着别人的工具走的（Tracy）；
  经它们自己留的钩子接上我们的分配器、锁、日志（[std.md](std.md) 第 9 节），不 fork。

| 原来要 fork 的 | 现在 | 理由 |
|---|---|---|
| minicoro | 自己写 `std.core.co` 的有栈协程，切栈的几十行汇编放运行时（参考 minicoro、boost.context） | 小；协程只有有栈的（用户 2026-12-17 定），事件版 `Io`、生成器都用它 |
| enkiTS | 自己写 `std.thread.tasks`（工作窃取，参考 enkiTS、Zig、Rayon） | 任务池的核心：等待时帮着跑、和 `Io` 配合、取消、锁检查都要贴着我们的设计 |
| libuv | 自己写事件版 `Io` 的后端：Windows IOCP、Linux io_uring（老内核退回 epoll）；Windows 的管道、子进程、控制台、文件监视照 libuv 的代码来 | 它的回调模型、自带线程池和“等 IO 就让出协程 + 结构化取消”不合；只要两个平台；Zig 的 `std.Io` 也是自己做的 |
| yyjson | 自己写 `std.core.json`（编译期反射直接解析成结构体；速度参考 yyjson、simdjson，SIMD 第六批） | 不经 DOM；显式分配器、错误带路径、接 `schema.parse` |
| PCRE2 | 自己写 RE2 那样的 `std.core.regex`（自动机、线性时间，编译期编成状态表；不做反向引用和环视）；要 PCRE 特性的另做直接调的官方包 | PCRE2 太大；编译期编正则是我们的长处 |
| utf8proc | 自己写 `std.core.text`，Unicode 的表用脚本从 UCD 生成 | 表 + 几个算法 |
| mimalloc | 自己写 `std.core.heap.Gpa`（线程本地的堆、按大小分页、跨线程的释放延后归还，参考 mimalloc） | 用户 2026-12-10 定；std 的根基 |
| Ryu、rapidhash、CRC32、BLAKE3 | 自己写 | 小 |
| Tracy | 直接调 `TracyC.h`：v0.15 的客户端原样放在 `runtime/third_party/tracy`（跟工具链走），`--profile` 时进程内编、按内容缓存、按 C++ 链；`std.core.prof` 包一层 | 大；协议跟着 Tracy 界面的版本走，重写就得一直追上游 |
| VMA、HarfBuzz（C++ 引擎在用） | 直接调它们的 C 接口，经分配回调、锁宏、`hb_malloc_impl` 这些钩子接上 | 大；细节多（驱动的坑、文字整形） |
| SQLite、mbedTLS、FreeType、zstd、miniaudio、Jolt……（官方包、用到时） | 直接调，经各自的钩子接上 | 大 / 安全相关 / 格式复杂 |

- 运行时都在 std 里（panic、崩溃处理、切栈、符号化、热重载、覆盖率计数的写出），链接 basalt 程序不编任何 C（2026-12-17）。
- 还要 fork 的只有两种：只认 MSVC 的（第 5 节），和缺了非要不可的钩子的。fork 时照下表的规矩：

| 规矩 | 做法 |
|---|---|
| 只加不改 | 上游的 C 接口和行为一个字不改（别人照上游的文档用照样对）；新东西都放在钩子、编译开关和 `*_bs` 入口里（syntax.md 第 17.7 节） |
| 先用钩子和宏 | 库本来就留了换分配器、换锁、换文件读写的钩子或编译期开关的，先用它们，钩子不够的地方再动源码 |
| 改动做成小提交 | fork 仓库里是"上游某个版本 + 几个小提交"；根目录放一份 `BASALT.md`：基于哪个上游版本、改了什么、每处为什么 |
| 跟上游 | 上游发新版时把这几个提交重放上去；安全相关的库（TLS、SQLite……）只接钩子、改动最少，上游一出安全修复就跟进 |
| 回馈上游 | 通用的改动（补 llvm-mingw 的分支、补 `userdata`、补分配器钩子）提 PR 给上游，合进去了就从 fork 里去掉 |
| 许可 | 保留原始的署名和许可声明，fork 照上游的许可发布 |
| 引用 | fork 做成包（`package.jsonc` 里记上游地址和版本），和别的外部包一样用链接 + 哈希引用 |
| 热重载 | 编进不热重载的 `deps` DLL（第 4.4 节） |

- C++ 库（用户 2026-12-09 定）：用它们自己留的钩子（Jolt 的 `JPH::Allocate` / `JobSystem`、VMA 的分配和锁宏……）接上 `basalt_std.h` / `basalt_std.hpp`，
  共用进程的线程池、内存、锁。和 basalt 只经 C 接口互通，不生成 C++ 转接层；C++ 的源文件进程内用 clang++ 编、链 libc++（第五批）。

### 5.2 目标平台和交叉编译（`--target=`）

- 默认编给这台机器；`build` / `test` / `test-cases` 带 `--target=` 交叉编译（`run` 、`--hot` 只认本机）。认的短名字在 `selfhost/platform/target.bsl` 的 `known`：
  x86_64 / aarch64 / riscv64 / loongarch64 / powerpc64le / s390x / mips64el 和 32 位的 i686 / armv7 的 Linux（`x86_64-linux`……）、`x86_64-linux-musl`，
  `x86_64-windows`、`aarch64-windows`、`aarch64-macos`、`x86_64-android`、`aarch64-android`；也认完整的三元组（`aarch64-linux-gnu`、`mips64el-linux-gnuabi64`、`x86_64-alpine-linux-musl`……）。
  输出放在 `<out-dir>/bin/<目标>-<档>/`。
- 各要什么：
  - **Linux 的别的架构**：目标的 C 库（Debian / Ubuntu 的 `libc6-dev-<架构>-cross`、`libgcc-14-dev-<架构>-cross`，clang 按三元组自己找）；
    在 x86_64 上用 qemu-user，例如 `QEMU_LD_PREFIX=/usr/aarch64-linux-gnu basalt test-cases --target=aarch64-linux --runner=/usr/bin/qemu-aarch64`。
    CI 在 Ubuntu 24.04 保留交叉 C 库和 GCC 版本，单独校验、解包并显式调用 Debian 的静态 QEMU 11.1.3。i686 和本机 musl 直接运行。
    `test-cases --runner=…` 运行普通用例时按 `BASALT_TEST_TIMEOUT` 的正整数秒数限制每档的进程时间，含模拟器启动。未设置、为零或值无效时仍为 60 秒。进程超时会单独报出档位、时限和已有输出。测试程序内部仍按单项测试计时。
    7 个模拟目标还用 `build std/core --test` 与 `build std/diag --test` 交叉构建测试程序，由同一 QEMU 分别筛选 `LEB128`、`软浮点：格式`、`软件的整数运算`、`DWARF` 和 `ELF`。每组必须有用例执行且零失败。
    Cortex-M 在 Debian 13 容器安装 backports 的 `qemu-system-arm`。两条路径都在运行前打印版本并检查 `QEMU_MIN_VERSION`；升级时同步改工作流里的版本、用户态包 URL、快照地址和 SHA-256。
  - **musl**（自己定的：静态链接，同 Rust、Zig 的 musl 目标，编出来的程序拷到哪台 Linux 都能跑）：Debian / Ubuntu 的 `musl-dev`（只有本机的架构），
    或者 `BASALT_MUSL_SYSROOT` 指向装了 musl-dev 和 gcc 的 Alpine 根目录（别的架构；编译器内建的函数、展开器用它的 libgcc）。静态链接的程序不能 `dlopen`，
    也没有 C++ 的标准库；x86_64 上没有四精度的数学函数。
  - **Windows ARM64**：llvm-mingw 自带 sysroot，哪里都能编。
  - **macOS**：要苹果的 SDK（`xcrun` 或者 `SDKROOT`），在 Mac 上编（不从别的系统交叉编译）。
  - **安卓**：NDK（`ANDROID_NDK_HOME`）；程序经 `test-cases --runner=…` 推到设备上跑。
- 各平台的差别（C 的调用约定、`#tail`、f128 的数学函数、`#cpu_supports`、协程的蹦床……）和进度在 plan.md 的“其他操作系统和 CPU 架构”一行。

## 6. 明确不做的（用户 2026-12-09 定）

- 测试结果缓存（"代码没变、上次通过了就不跑"）；测试的多进程分片并行；接住真崩溃（Windows SEH、Linux 信号）。
- 全机器共享的目标文件缓存和它的清理策略；依赖的泛型实例按编译档挪到单独的文件；发布构建合成一个大文件编（只留 ThinLTO）。
- 热重载里结构体布局变了按字段搬状态（布局一变就重新 `init`）、跨重载的函数表（`#fn_id`；旧版本不卸载以后也用不着）。
- 同一个包几个版本并存（改成一个版本 + `overrides`）。
- ~~从源码自己编 LLVM（连带 PGO、ThinLTO、换分配器）~~：用户 2026-12-13 改了——工具链必要时可以重编，甚至 fork 适当修改、留好钩子；2026-12-19 起整个工具链从 fork 自己编（docs/toolchain.md 第 3 节），还做了换 LLVM 用的分配器（用户同一天定要做，daemon.md 第 1.1 节）。
  整编 LLVM / clang 暂不做（自己定的，用户同一天问过“按 CPU 档重编有没有意义”）：llvm-mingw 的发布版已经是 ThinLTO + PGO 编的；
  编译器是指针追逐、分支多的整数代码，按 x86-64-v3 重编公开的测量里只快 1～3%，自己重编丢了 PGO 反而更慢；小程序的时间在起进程、读包、链接上。
  真要榨工具链本身时的先后：用 basalt 的编译负载重做 PGO、Linux 上 BOLT（不支持 PE）、最后才是按 CPU 档——等常驻进程做完、大程序里 LLVM 成了大头再看。常驻进程照旧链 llvm-mingw 现成的 `libLLVM` / `libclang-cpp`。
- 同一个文件夹别的文件**不是 `pub`** 的声明也直接看得见（只放开 `pub` 的；第 1 节）。
- MSVC 目标（`windows-msvc`）：Windows 只用 llvm-mingw；只认 MSVC 的库 fork 改（第 5 节）。
- 把第三方 C 库尽量 fork 进来接上我们的系统（用户 2026-12-10 改：中小的自己写、大的经钩子直接调，第 5.1 节）。
- 以前就不做的：不做签名摘要、不发布预编译产物（用户 2026-12-07）；不做在常驻测试进程里打补丁的 `test --watch`（用户 2026-12-08）。
