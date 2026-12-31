# basalt for VS Code

Language support for **basalt** (`.bsl`).

- Syntax highlighting: keywords, `#builtins`, `@annotations`, enum literals (`.name`), escapes, `$"…{expr:fmt}…"`
  interpolation with code highlighting inside the holes, multi-line `\\` strings.
- From `basalt lsp`: diagnostics (with related notes), hover (the declaration and type of a name, the type of any other
  expression), go to definition (across imports), find references, completion (names in scope, fields and methods after
  `.`, enum members after `.` where a type is expected, `@` attributes, keywords), rename (locals, parameters and non-`pub`
  functions and globals), semantic highlighting (parameters, fields, functions, types, read-only names), outline,
  formatting (`basalt fmt`'s one format). Unsaved edits are analyzed in the background.
- Comment toggling, bracket pairs, `///` / `//!` / `\\` continued on Enter.
- Run, debug and test: **Run / Debug / Hot Reload** code lenses above `pub fn main`, **Bench** above `bench` blocks, the run
  button in the editor title, editor and explorer context menus, `basalt` tasks (Terminal → Run Task, or
  `{ "type": "basalt", "command": "run", "file": … }` in tasks.json) with the `$basalt` problem matcher, **basalt: Toggle
  Release Mode**.
- Testing view: `test` and `fuzz` blocks (a fuzz block runs its corpus); **Run** (failures point at the failing `#expect`),
  **Debug** (the test program under the debugger, only the selected tests) and **Coverage** (`basalt test --coverage`,
  shown per line in the editor).
- Debugging: a `basalt` debug type (F5 on a `.bsl` file, or `{ "type": "basalt", "request": "launch", "program": "${file}" }`
  in launch.json; `"request": "attach"` picks a running process and leaves it running afterwards). On Windows and Linux x64 it uses the built-in `basalt dap` when available. Set `"debugger": "lldb"`
  to use the toolchain's LLDB adapter and its type formatters. Other platforms use LLDB by default.
- In Restricted Mode only highlighting works; `basalt lsp` and the commands start once the folder is trusted.

The extension looks for `basalt` in this order: the `basalt.path` setting, the workspace's `build/<preset>/` output (the
compiler repository: the newer of the release and debug presets), then `PATH`. The status item next to the language mode
shows the server state; click it (or run **basalt: Restart Language Server**) to restart.

## Development

```powershell
npm install
npm test          # grammar assertions + keywords vs the compiler + integration tests in a downloaded VS Code
npm run package   # basalt-<version>.vsix
```

The integration tests use the repository's `build/win-debug` (or `build/linux-debug`) basalt: build it first.
Grammar assertions are generated from `test/grammar/generate.mjs` (edit the cases there).
