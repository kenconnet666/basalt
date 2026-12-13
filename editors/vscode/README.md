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
  in launch.json). It builds the program first and debugs it with the toolchain's `lldb-dap` (from `basalt env`, no other
  extension needed), with basalt's LLDB formatters for slices, optionals, error unions and tagged unions.
- In Restricted Mode only highlighting works; `basalt lsp` and the commands start once the folder is trusted.

The extension looks for `basalt` in this order: the `basalt.path` setting, the workspace's `build/<preset>/` output (the
compiler repository: the newer of the release and debug presets), then `PATH`. The status item next to the language mode
shows the server state; click it (or run **basalt: Restart Language Server**) to restart.

`basalt.languageServer` picks the server: `selfhost` (default) runs `basalt-selfhost lsp`, the language server written in
basalt, from the same folder as `basalt` (`build.ps1` / `build.sh` build it there; when it isn't there, `basalt lsp` runs
instead); `builtin` runs `basalt lsp`, the C++ compiler's own. Both have the same features; the integration tests run against each.

## Development

```powershell
npm install
npm test          # grammar assertions + keywords vs the compiler + integration tests in a downloaded VS Code
npm run package   # basalt-<version>.vsix
```

The integration tests use the repository's `build/win-debug` (or `build/linux-debug`) basalt: build it first.
Grammar assertions are generated from `test/grammar/generate.mjs` (edit the cases there).
