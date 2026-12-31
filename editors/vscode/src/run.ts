// 运行、测试、调试：basalt 的任务（build / run / test / bench / dump，"运行任务"里也有）、诊断进"问题"面板（问题匹配器 $basalt）、
// pub fn main 上方的 CodeLens、编辑器右上角的运行按钮、测试面板（test / fuzz 块：运行、调试、覆盖率三种跑法），
// 调试先 basalt build。优先用 basalt dap，也能显式选 LLDB。
// 做法参考 vscode-zig 的任务和测试提供者、vscode-clangd 的结构。
import { spawn } from 'child_process';
import * as fs from 'fs';
import * as os from 'os';
import * as path from 'path';
import * as vscode from 'vscode';
import { basaltEnv, findExecutable } from './client';

// ---------------------------------------------------------------- 文件里的入口

export interface Entry {
  name: string;
  line: number; // 0 起
  kind: 'test' | 'fuzz' | 'bench';
}

export interface Entries {
  main: number | undefined; // pub fn main 所在的行（0 起）
  tests: Entry[]; // test 和 fuzz 块（basalt test 都跑：模糊测试块跑一遍语料）
  benches: Entry[];
}

/** 顶层的 pub fn main 和 test / fuzz / bench "名字"（按行找；// 注释和字符串里的不会在行首对上，
 *  //* … *// 块里的跳过：块注释的开头结尾各自单独一行、能嵌套，syntax.md 第 1 节） */
export function parseEntries(text: string): Entries {
  const out: Entries = { main: undefined, tests: [], benches: [] };
  const lines = text.split(/\r?\n/);
  let depth = 0;
  for (let i = 0; i < lines.length; i++) {
    const l = lines[i]!;
    const mark = l.trim();
    if (mark === '//*') depth++;
    else if (mark === '*//' && depth > 0) depth--;
    if (depth > 0 || mark === '*//') continue;
    if (out.main === undefined && /^pub\s+fn\s+main\s*\(/.test(l)) out.main = i;
    const m = /^(test|fuzz|bench)\s+"((?:[^"\\]|\\.)*)"/.exec(l);
    if (!m) continue;
    const e: Entry = { name: m[2]!.replace(/\\(.)/g, '$1'), line: i, kind: m[1] as Entry['kind'] };
    (e.kind === 'bench' ? out.benches : out.tests).push(e);
  }
  return out;
}

// ---------------------------------------------------------------- 命令行

export type BasaltCommand = 'build' | 'run' | 'run-hot' | 'test' | 'bench' | 'dump-tokens' | 'dump-llvm' | 'dump-c-import';

interface BasaltTaskDefinition extends vscode.TaskDefinition {
  command: BasaltCommand;
  file: string;
  release?: boolean;
  filter?: string;
}

const COMMAND_ARGS: Record<BasaltCommand, string[]> = {
  build: ['build'], run: ['run'], 'run-hot': ['run', '--hot'], test: ['test'], bench: ['bench'],
  'dump-tokens': ['dump', 'tokens'], 'dump-llvm': ['dump', 'llvm'], 'dump-c-import': ['dump', 'c-import'],
};
const OPTIMIZABLE = new Set<BasaltCommand>(['build', 'run', 'run-hot', 'test', 'dump-llvm']); // bench 本来就是 -O2

function folderOf(file: string): vscode.WorkspaceFolder | undefined {
  return vscode.workspace.getWorkspaceFolder(vscode.Uri.file(file)) ?? vscode.workspace.workspaceFolders?.[0];
}

/** 程序在哪个目录跑（basalt-out/ 也在这）：工作区文件夹，没有就是文件所在的目录 */
function cwdOf(file: string): string {
  return folderOf(file)?.uri.fsPath ?? path.dirname(file);
}

function releaseMode(): boolean {
  return vscode.workspace.getConfiguration('basalt').get<boolean>('release', false);
}

/** basalt 的命令行：子命令 文件 [--release] [-- 名字片段] */
export function commandArgs(def: BasaltTaskDefinition): string[] {
  const args = [...COMMAND_ARGS[def.command], def.file];
  if (def.release && OPTIMIZABLE.has(def.command)) args.push('--release');
  if ((def.command === 'test' || def.command === 'bench') && def.filter) args.push('--', def.filter);
  return args;
}

function makeTask(def: BasaltTaskDefinition): vscode.Task {
  const folder = folderOf(def.file);
  const exe = findExecutable() ?? 'basalt';
  const release = def.release && OPTIMIZABLE.has(def.command) ? ' (release)' : '';
  const name = `${COMMAND_ARGS[def.command].join(' ')} ${path.basename(def.file)}${def.filter ? `: ${def.filter}` : ''}${release}`;
  const task = new vscode.Task(def, folder ?? vscode.TaskScope.Workspace, name, 'basalt',
    new vscode.ProcessExecution(exe, commandArgs(def), { cwd: cwdOf(def.file) }), ['$basalt']);
  if (def.command === 'build') task.group = vscode.TaskGroup.Build;
  if (def.command === 'test') task.group = vscode.TaskGroup.Test;
  if (def.command === 'run-hot') task.isBackground = true;
  task.presentationOptions = { reveal: vscode.TaskRevealKind.Always, panel: vscode.TaskPanelKind.Shared, clear: true };
  return task;
}

/** 执行一个任务，等它结束，返回退出码 */
async function runTask(task: vscode.Task): Promise<number | undefined> {
  const execution = await vscode.tasks.executeTask(task);
  return new Promise((resolve) => {
    const sub = vscode.tasks.onDidEndTaskProcess((e) => {
      if (e.execution === execution) {
        sub.dispose();
        resolve(e.exitCode);
      }
    });
  });
}

/** 跑 basalt，标准输出和标准错误进同一个文件（同一个句柄，先后不乱：#expect 的输出、panic、FAIL 行、错误的调用栈按发生的顺序） */
export async function runCaptured(exe: string, args: string[], cwd: string, token?: vscode.CancellationToken): Promise<{ output: string; code: number | null }> {
  const tmp = path.join(os.tmpdir(), `basalt-vscode-${process.pid}-${Date.now()}-${Math.random().toString(36).slice(2)}.log`);
  const fd = fs.openSync(tmp, 'w');
  try {
    const code = await new Promise<number | null>((resolve) => {
      const child = spawn(exe, args, { cwd, stdio: ['ignore', fd, fd] });
      const sub = token?.onCancellationRequested(() => child.kill());
      child.on('close', (c) => (sub?.dispose(), resolve(c)));
      child.on('error', (err) => {
        sub?.dispose();
        fs.writeSync(fd, `${err}\n`);
        resolve(null);
      });
    });
    return { output: fs.readFileSync(tmp, 'utf8'), code };
  } finally {
    fs.closeSync(fd);
    fs.rmSync(tmp, { force: true });
  }
}

// ---------------------------------------------------------------- 测试结果

export interface TestOutcome {
  ok: boolean;
  skipped?: boolean; // 测试自己说这台机器跑不了（return error.skip）
  message?: string;
  file?: string; // 出事的地方（#expect 那行，没有就是测试块那行）
  line?: number; // 1 起
}

/** 测试程序的输出（std.diag.runner 的 bs_test_main）：过了的 "ok   名字"；没过的 "FAIL 名字  (文件:行)"，
 *  它前面是这个测试打的（#expect 的原文和两边的值、panic、泄漏），后面紧跟的 "error.X" 和缩进的调用栈是没接住的错误。
 *  表测试的每组、模糊测试块的每个语料各一行（名字[下标]）。开始了没有结果的是程序中途崩了 */
export function parseTestOutput(output: string): Map<string, TestOutcome> {
  const results = new Map<string, TestOutcome>();
  let pending: string[] = [];
  let lastFailed: TestOutcome | undefined;
  for (const line of output.split(/\r?\n/)) {
    const ok = /^ok {3}(.+)$/.exec(line);
    if (ok) {
      results.set(ok[1]!, { ok: true });
      pending = [];
      lastFailed = undefined;
      continue;
    }
    const skip = /^skip (.+)$/.exec(line);
    if (skip) {
      results.set(skip[1]!, { ok: true, skipped: true });
      pending = [];
      lastFailed = undefined;
      continue;
    }
    const fail = /^FAIL (.+?) {2}\((.*)\)$/.exec(line);
    if (fail) {
      const outcome: TestOutcome = { ok: false, message: pending.join('\n') || 'failed' };
      const at = pending.map((l) => /^(.+?\.bsl):(\d+): /.exec(l)).find((m) => m) ?? /^(.+?\.bsl):(\d+)$/.exec(fail[2]!);
      if (at) (outcome.file = at[1]), (outcome.line = Number(at[2]));
      else if (!pending.length) outcome.message = fail[2];
      results.set(fail[1]!, outcome);
      pending = [];
      lastFailed = outcome;
      continue;
    }
    if (lastFailed && /^(error[.#]|  )/.test(line)) {
      lastFailed.message = lastFailed.message === 'failed' ? line : `${lastFailed.message}\n${line}`;
      continue;
    }
    lastFailed = undefined;
    if (line.trim() && !/^\d+ passed, \d+ failed/.test(line)) pending.push(line);
  }
  return results;
}

/** 一个测试块的结果：名字对上的那行，或者表测试 / 模糊测试的各组（名字[…]）合起来 */
export function outcomeOf(results: Map<string, TestOutcome>, name: string): TestOutcome | undefined {
  const exact = results.get(name);
  if (exact) return exact;
  const parts = [...results].filter(([k]) => k.startsWith(`${name}[`) && k.endsWith(']'));
  if (!parts.length) return undefined;
  const failed = parts.filter(([, r]) => !r.ok);
  if (!failed.length) return { ok: true, skipped: parts.every(([, r]) => r.skipped) };
  const first = failed[0]![1];
  return { ok: false, message: failed.map(([k, r]) => `${k}: ${r.message}`).join('\n'), file: first.file, line: first.line };
}

/** 一个文件的覆盖：每行跑了几次；每行上的分支（条件的真、假，按 BRDA 的顺序；没走到条件的是 0） */
export interface LcovFile {
  lines: Map<number, number>;
  branches: Map<number, number[]>;
}

/** lcov（basalt test --coverage 写的，输出里 "coverage: lcov: 路径"）：每个文件每行跑了几次、每行的分支走了几次 */
export function parseLcov(text: string): Map<string, LcovFile> {
  const files = new Map<string, LcovFile>();
  let cur: LcovFile | undefined;
  for (const l of text.split(/\r?\n/)) {
    if (l.startsWith('SF:')) files.set(l.slice(3), (cur = { lines: new Map(), branches: new Map() }));
    else if (l.startsWith('DA:') && cur) {
      const [line, count] = l.slice(3).split(',');
      cur.lines.set(Number(line), Number(count));
    } else if (l.startsWith('BRDA:') && cur) {
      const [line, , , taken] = l.slice(5).split(',');
      const n = Number(line);
      const list = cur.branches.get(n) ?? [];
      list.push(taken === '-' ? 0 : Number(taken));
      cur.branches.set(n, list);
    }
  }
  return files;
}

// ---------------------------------------------------------------- 组件

export class BasaltRunner implements vscode.Disposable {
  private readonly disposables: vscode.Disposable[] = [];
  readonly tests = vscode.tests.createTestController('basalt', 'basalt');
  private readonly lensesChanged = new vscode.EventEmitter<void>();
  private readonly coverage = new WeakMap<vscode.FileCoverage, vscode.StatementCoverage[]>();

  constructor(private readonly output: vscode.LogOutputChannel) {
    const cmd = (id: string, f: (...args: any[]) => unknown) => this.disposables.push(vscode.commands.registerCommand(id, f));
    cmd('basalt.run', (uri?: vscode.Uri) => this.runCommand('run', uri));
    cmd('basalt.runHot', (uri?: vscode.Uri) => this.runCommand('run-hot', uri));
    cmd('basalt.build', (uri?: vscode.Uri) => this.runCommand('build', uri));
    cmd('basalt.test', (uri?: vscode.Uri, filter?: string) => this.runCommand('test', uri, filter));
    cmd('basalt.bench', (uri?: vscode.Uri, filter?: string) => this.runCommand('bench', uri, filter));
    cmd('basalt.debug', (uri?: vscode.Uri) => {
      const file = this.fileOf(uri);
      return file && vscode.debug.startDebugging(folderOf(file), { type: 'basalt', request: 'launch', name: `basalt: ${path.basename(file)}`, program: file });
    });
    cmd('basalt.dump', async (uri?: vscode.Uri) => {
      const kinds: { label: string; description: string; command: BasaltCommand }[] = [
        { label: 'tokens', description: 'the lexer output', command: 'dump-tokens' },
        { label: 'llvm', description: 'the generated LLVM IR', command: 'dump-llvm' },
        { label: 'c-import', description: 'C headers translated to basalt', command: 'dump-c-import' },
      ];
      const pick = await vscode.window.showQuickPick(kinds, { placeHolder: 'Dump what for the current file?' });
      if (pick) await this.runCommand(pick.command, uri);
    });
    cmd('basalt.toggleRelease', async () => {
      const cfg = vscode.workspace.getConfiguration('basalt');
      await cfg.update('release', !releaseMode(), vscode.ConfigurationTarget.Workspace);
      void vscode.window.showInformationMessage(`basalt: ${releaseMode() ? 'release (optimized)' : 'debug'} mode`);
    });

    this.disposables.push(
      vscode.tasks.registerTaskProvider('basalt', {
        provideTasks: () => {
          const doc = vscode.window.activeTextEditor?.document;
          if (doc?.languageId !== 'basalt' || doc.isUntitled) return [];
          const entries = parseEntries(doc.getText());
          const commands: BasaltCommand[] = ['build'];
          if (entries.main !== undefined) commands.push('run', 'run-hot');
          if (entries.tests.length) commands.push('test');
          if (entries.benches.length) commands.push('bench');
          return commands.map((command) => makeTask({ type: 'basalt', command, file: doc.uri.fsPath, release: releaseMode() }));
        },
        // tasks.json 里写的 { "type": "basalt", "command": …, "file": … }
        resolveTask: (task) => {
          const def = task.definition as BasaltTaskDefinition;
          return def.command && def.file ? makeTask(def) : undefined;
        },
      }),
      vscode.languages.registerCodeLensProvider({ language: 'basalt', scheme: 'file' }, {
        onDidChangeCodeLenses: this.lensesChanged.event,
        provideCodeLenses: (doc) => {
          const entries = parseEntries(doc.getText());
          const lenses: vscode.CodeLens[] = [];
          if (entries.main !== undefined) {
            const range = new vscode.Range(entries.main, 0, entries.main, 0);
            lenses.push(
              new vscode.CodeLens(range, { title: '$(play) Run', command: 'basalt.run', arguments: [doc.uri] }),
              new vscode.CodeLens(range, { title: '$(debug-alt) Debug', command: 'basalt.debug', arguments: [doc.uri] }),
              new vscode.CodeLens(range, { title: '$(flame) Hot Reload', command: 'basalt.runHot', arguments: [doc.uri] }),
            );
          }
          for (const b of entries.benches) {
            lenses.push(new vscode.CodeLens(new vscode.Range(b.line, 0, b.line, 0), { title: '$(dashboard) Bench', command: 'basalt.bench', arguments: [doc.uri, b.name] }));
          }
          return lenses;
        },
      }),
      vscode.commands.registerCommand('basalt.pickProcess', pickProcess),
      vscode.debug.registerDebugConfigurationProvider('basalt', {
        provideDebugConfigurations: () => [{ type: 'basalt', request: 'launch', name: 'basalt: current file', program: '${file}' }],
        // 没有 launch.json 时按 F5：调试当前的 .bsl
        resolveDebugConfiguration: (_folder, config) => {
          if (!config.type && !config.request && !config.name) {
            const doc = vscode.window.activeTextEditor?.document;
            if (doc?.languageId !== 'basalt') return config;
            return { type: 'basalt', request: 'launch', name: `basalt: ${path.basename(doc.fileName)}`, program: doc.fileName };
          }
          return config;
        },
        resolveDebugConfigurationWithSubstitutedVariables: (_folder, config) => this.prepareLaunch(config),
      }),
      vscode.debug.registerDebugAdapterDescriptorFactory('basalt', {
        createDebugAdapterDescriptor: async (session) => {
          const dap = session.configuration['basaltDap'] as string | undefined;
          if (!dap) throw new Error('basalt: missing debug adapter (see `basalt env`)');
          return new vscode.DebugAdapterExecutable(dap, session.configuration['basaltNative'] ? ['dap'] : []);
        },
      }),
      this.lensesChanged,
      this.tests,
    );
    this.setupTests();
  }

  dispose(): void {
    this.disposables.forEach((d) => d.dispose());
  }

  private fileOf(uri?: vscode.Uri): string | undefined {
    const target = uri ?? vscode.window.activeTextEditor?.document.uri;
    if (!target || target.scheme !== 'file') {
      void vscode.window.showWarningMessage('basalt: open a .bsl file first');
      return undefined;
    }
    return target.fsPath;
  }

  async runCommand(command: BasaltCommand, uri?: vscode.Uri, filter?: string): Promise<number | undefined> {
    const file = this.fileOf(uri);
    if (!file) return undefined;
    await vscode.workspace.saveAll(false);
    return runTask(makeTask({ type: 'basalt', command, file, release: releaseMode(), filter }));
  }

  // ---------------------------------------------------------------- 调试

  /** program 是 .bsl 时先编（basalt build [--tests]，产物的路径是输出的最后一行），换成产物；适配器由 basalt env 报告 */
  async prepareLaunch(config: vscode.DebugConfiguration): Promise<vscode.DebugConfiguration | undefined> {
    const exe = findExecutable();
    if (!exe) {
      void vscode.window.showErrorMessage('basalt: executable not found (set basalt.path)');
      return undefined;
    }
    const env = await basaltEnv(exe);
    const native = config['debugger'] !== 'lldb' && env.dap && fs.existsSync(env.dap);
    if (!native && (!env.lldb_dap || !fs.existsSync(env.lldb_dap))) {
      void vscode.window.showErrorMessage(`basalt: lldb-dap not found${env.error ? `: ${env.error}` : env.lldb_dap ? ` at ${env.lldb_dap}` : ''}`);
      return undefined;
    }
    if (config.request === 'attach') {
      const pid = config['processId'] ?? (await pickProcess());
      if (pid === undefined || pid === '') return undefined;
      return { ...config, processId: pid, basaltDap: native ? env.dap : env.lldb_dap, basaltNative: Boolean(native), pid: Number(pid) };
    }
    const program = String(config['program'] ?? '');
    const cwd = String(config['cwd'] ?? (program ? cwdOf(program) : ''));
    let built = program;
    if (program.endsWith('.bsl')) {
      await vscode.workspace.saveAll(false);
      const args = ['build', program];
      if (config['tests']) args.push('--tests');
      if (releaseMode()) args.push('--release');
      this.output.info(`${exe} ${args.join(' ')}`);
      const { output, code } = await runCaptured(exe, args, cwd);
      if (code !== 0) {
        this.output.error(output);
        const pick = await vscode.window.showErrorMessage(`basalt: building ${path.basename(program)} failed`, 'Show Output');
        if (pick) this.output.show();
        return undefined;
      }
      built = path.resolve(cwd, output.trim().split(/\r?\n/).pop()!.trim()); // 打出来的路径相对 cwd；lldb-dap 不按 cwd 解析 program
    }
    if (native) return { ...config, program: built, cwd, basaltDap: env.dap, basaltNative: true };
    const formatters = env.lldb_formatters && fs.existsSync(env.lldb_formatters) ? [`command script import "${env.lldb_formatters}"`] : [];
    const { tests: _tests, ...rest } = config;
    return { ...rest, program: built, cwd, initCommands: [...formatters, ...((config['initCommands'] as string[] | undefined) ?? [])], basaltDap: env.lldb_dap, basaltNative: false };
  }

  // ---------------------------------------------------------------- 测试面板

  private setupTests(): void {
    this.tests.resolveHandler = async (item) => {
      if (!item) await this.discoverWorkspace();
    };
    this.tests.refreshHandler = () => this.discoverWorkspace();
    this.tests.createRunProfile('Run', vscode.TestRunProfileKind.Run, (request, token) => this.runTests(request, token, false), true);
    this.tests.createRunProfile('Debug', vscode.TestRunProfileKind.Debug, (request, token) => this.debugTests(request, token), true);
    const cov = this.tests.createRunProfile('Coverage', vscode.TestRunProfileKind.Coverage, (request, token) => this.runTests(request, token, true), true);
    cov.loadDetailedCoverage = async (_run, file) => this.coverage.get(file) ?? [];
    const watcher = vscode.workspace.createFileSystemWatcher('**/*.bsl');
    watcher.onDidCreate((u) => this.updateFile(u));
    watcher.onDidChange((u) => this.updateFile(u));
    watcher.onDidDelete((u) => this.tests.items.delete(u.toString()));
    this.disposables.push(
      watcher,
      vscode.workspace.onDidOpenTextDocument((d) => d.languageId === 'basalt' && this.updateFile(d.uri, d.getText())),
      vscode.workspace.onDidChangeTextDocument((e) => {
        if (e.document.languageId !== 'basalt') return;
        this.updateFile(e.document.uri, e.document.getText());
        this.lensesChanged.fire();
      }),
    );
    vscode.workspace.textDocuments.filter((d) => d.languageId === 'basalt').forEach((d) => this.updateFile(d.uri, d.getText()));
  }

  private async discoverWorkspace(): Promise<void> {
    const files = await vscode.workspace.findFiles('**/*.bsl', '{**/node_modules/**,**/build/**,**/.vscode-test/**,**/basalt-out/**,**/out/**}');
    files.forEach((u) => this.updateFile(u));
  }

  /** 一个文件的 test / fuzz 块进测试面板：文件一项、每个块一项（带位置，行号旁出 ▶） */
  private updateFile(uri: vscode.Uri, text?: string): void {
    if (uri.scheme !== 'file') return;
    let body = text;
    if (body === undefined) {
      try {
        body = fs.readFileSync(uri.fsPath, 'utf8');
      } catch {
        return;
      }
    }
    // 语法断言用例（vscode-tmgrammar-test 的 "// SYNTAX TEST" 文件头）不是程序
    const tests = body.startsWith('// SYNTAX TEST') ? [] : parseEntries(body).tests;
    if (!tests.length) {
      this.tests.items.delete(uri.toString());
      return;
    }
    const fileItem = this.tests.items.get(uri.toString()) ?? this.tests.createTestItem(uri.toString(), vscode.workspace.asRelativePath(uri), uri);
    fileItem.children.replace(tests.map((t) => {
      const item = this.tests.createTestItem(`${uri.toString()}#${t.name}`, t.name, uri);
      item.range = new vscode.Range(t.line, 0, t.line, 0);
      if (t.kind === 'fuzz') item.description = 'fuzz corpus';
      return item;
    }));
    this.tests.items.add(fileItem);
  }

  /** 按文件分组：整个文件的一项就跑全部，单个测试按名字筛 */
  private groupByFile(request: vscode.TestRunRequest): { file: vscode.TestItem; only?: vscode.TestItem[] }[] {
    const jobs = new Map<string, { file: vscode.TestItem; only?: vscode.TestItem[] }>();
    const requested = request.include ?? [...this.tests.items].map(([, item]) => item);
    for (const item of requested) {
      const fileItem = item.parent ?? item;
      const job = jobs.get(fileItem.id) ?? { file: fileItem, only: [] };
      if (item.parent && job.only) job.only.push(item);
      else job.only = undefined;
      jobs.set(fileItem.id, job);
    }
    return [...jobs.values()];
  }

  /** 编测试程序并跑（names 只跑名字里含其中一个的），按输出给出每个测试的结果；编不过时 results 为空、output 是诊断 */
  async runFileTests(file: string, names: string[] = [], coverage = false, token?: vscode.CancellationToken): Promise<{ results: Map<string, TestOutcome>; output: string; code: number | null; cwd: string }> {
    const cwd = cwdOf(file);
    const exe = findExecutable();
    if (!exe) return { results: new Map(), output: 'basalt executable not found', code: null, cwd };
    const args = ['test', file];
    if (releaseMode()) args.push('--release');
    if (coverage) args.push('--coverage');
    if (names.length) args.push('--', ...names);
    this.output.info(`${exe} ${args.join(' ')}`);
    const { output, code } = await runCaptured(exe, args, cwd, token);
    return { results: parseTestOutput(output), output, code, cwd };
  }

  private async runTests(request: vscode.TestRunRequest, token: vscode.CancellationToken, coverage: boolean): Promise<void> {
    const run = this.tests.createTestRun(request);
    await vscode.workspace.saveAll(false);
    for (const { file, only } of this.groupByFile(request)) {
      if (token.isCancellationRequested || !file.uri) break;
      const targets = only ?? [...file.children].map(([, c]) => c);
      targets.forEach((t) => run.started(t));
      const { results, output, cwd } = await this.runFileTests(file.uri.fsPath, only?.map((t) => t.label) ?? [], coverage, token);
      run.appendOutput(output.replace(/\r?\n/g, '\r\n'));
      for (const t of targets) {
        const r = outcomeOf(results, t.label);
        if (!r) run.errored(t, new vscode.TestMessage(results.size ? 'not run (the test program stopped before it)' : output || 'the test program did not run'));
        else if (r.skipped) run.skipped(t);
        else if (r.ok) run.passed(t);
        else {
          const message = new vscode.TestMessage(r.message ?? 'failed');
          if (r.file && r.line) message.location = new vscode.Location(vscode.Uri.file(path.resolve(cwd, r.file)), new vscode.Position(r.line - 1, 0));
          run.failed(t, message);
        }
      }
      if (coverage) this.addCoverage(run, output);
    }
    run.end();
  }

  /** 覆盖率：输出里 "coverage: lcov: 路径" 指向的 lcov，按行进 VS Code 的覆盖率视图；行上的条件的真、假两支挂在那行上（分支的比例 VS Code 自己算） */
  private addCoverage(run: vscode.TestRun, output: string): void {
    const lcov = /^coverage: lcov: (.+)$/m.exec(output)?.[1]?.trim();
    if (!lcov || !fs.existsSync(lcov)) return;
    for (const [file, { lines, branches }] of parseLcov(fs.readFileSync(lcov, 'utf8'))) {
      const details = [...lines].map(([line, count]) => {
        const at = new vscode.Position(line - 1, 0);
        const bs = (branches.get(line) ?? []).map((n, k) => new vscode.BranchCoverage(n, at, k % 2 === 0 ? 'true' : 'false'));
        return new vscode.StatementCoverage(count, at, bs);
      });
      const fc = vscode.FileCoverage.fromDetails(vscode.Uri.file(file), details);
      this.coverage.set(fc, details);
      run.addCoverage(fc);
    }
  }

  /** 调试测试：编出测试程序（basalt build --tests），在 lldb-dap 里跑，参数是选中的测试名（名字片段）；调试器里看结果 */
  private async debugTests(request: vscode.TestRunRequest, token: vscode.CancellationToken): Promise<void> {
    const run = this.tests.createTestRun(request);
    for (const { file, only } of this.groupByFile(request)) {
      if (token.isCancellationRequested || !file.uri) break;
      const targets = only ?? [...file.children].map(([, c]) => c);
      targets.forEach((t) => run.started(t));
      const config = { type: 'basalt', request: 'launch', name: `basalt test: ${file.label}`, program: file.uri.fsPath, tests: true, args: only?.map((t) => t.label) ?? [] };
      const started = await vscode.debug.startDebugging(folderOf(file.uri.fsPath), config, { testRun: run });
      if (started) {
        await new Promise<void>((resolve) => {
          const sub = vscode.debug.onDidTerminateDebugSession(() => (sub.dispose(), resolve()));
          token.onCancellationRequested(() => void vscode.debug.stopDebugging());
        });
      }
      targets.forEach((t) => run.skipped(t));
    }
    run.end();
  }
}

/** 挑一个正在跑的进程（附加用），给它的号；没挑是 undefined */
async function pickProcess(): Promise<string | undefined> {
  const windows = process.platform === 'win32';
  const { output } = await runCaptured(windows ? 'tasklist' : 'ps', windows ? ['/fo', 'csv', '/nh'] : ['-axo', 'pid=,comm='], os.homedir());
  const items = output.split(/\r?\n/).flatMap((line) => {
    const m = windows ? /^"([^"]+)","(\d+)"/.exec(line) : /^\s*(\d+)\s+(.+)$/.exec(line);
    if (!m) return [];
    const [name, pid] = windows ? [m[1], m[2]] : [path.basename(m[2]), m[1]];
    return [{ label: name, description: pid }];
  });
  items.sort((a, b) => Number(b.description) - Number(a.description));
  const pick = await vscode.window.showQuickPick(items, { title: 'Attach to Process', placeHolder: 'name or process id', matchOnDescription: true });
  return pick?.description;
}
