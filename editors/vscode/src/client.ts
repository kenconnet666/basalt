// basalt 的位置、basalt env，和 basalt lsp 的客户端：启动 / 重启 / 停止，语言状态项显示服务状态（结构照 vscode-clangd）。
// 受限模式（没信任的文件夹）不跑可执行文件，信任以后再启动。
// 语言服务器有两个（basalt.languageServer）：builtin 是编译器自己的 basalt lsp（C++），selfhost 是 basalt 写的那个
// （basalt-selfhost lsp，放在 basalt 旁边；第十三批“自举”的 ②，功能和 C++ 版对照过一样）。
import { execFile } from 'child_process';
import * as fs from 'fs';
import * as path from 'path';
import * as vscode from 'vscode';
import { LanguageClient, LanguageClientOptions, RevealOutputChannelOn, ServerOptions, State } from 'vscode-languageclient/node';

export const SELECTOR = [
  { language: 'basalt', scheme: 'file' },
  { language: 'basalt', scheme: 'untitled' },
];

const isFile = (p: string) => fs.existsSync(p) && fs.statSync(p).isFile();

/** basalt 在哪：设置 → 工作区里编译器仓库的构建输出（build/<预设>/，release 和 debug 里新的那个）→ PATH */
export function findExecutable(): string | undefined {
  const exe = process.platform === 'win32' ? 'basalt.exe' : 'basalt';
  const configured = vscode.workspace.getConfiguration('basalt').get<string>('path', '').trim();
  if (configured) return isFile(configured) ? configured : undefined;
  // 编译器仓库的构建输出：两个都有时用新的那个（另一个可能很久没编、缺新命令）
  const presets = process.platform === 'win32' ? ['win-release', 'win-debug'] : ['linux-release', 'linux-debug'];
  for (const folder of vscode.workspace.workspaceFolders ?? []) {
    const built = presets
      .map((preset) => path.join(folder.uri.fsPath, 'build', preset, exe))
      .filter(isFile)
      .sort((a, b) => fs.statSync(b).mtimeMs - fs.statSync(a).mtimeMs);
    if (built.length) return built[0];
  }
  for (const dir of (process.env['PATH'] ?? '').split(path.delimiter)) {
    if (dir && isFile(path.join(dir, exe))) return path.join(dir, exe);
  }
  return undefined;
}

/** basalt env 打出来的（工具链里的程序、运行时目录） */
export interface BasaltEnv {
  exe: string;
  target: string;
  runtime?: string;
  lldb_formatters?: string;
  clang?: string;
  lldb?: string;
  lldb_dap?: string;
  error?: string;
}

const envCache = new Map<string, { mtimeMs: number; env: BasaltEnv }>();

/** 问 basalt 它的工具链在哪；按可执行文件缓存（换了新编的 basalt 重新问） */
export async function basaltEnv(exe: string): Promise<BasaltEnv> {
  const mtimeMs = fs.statSync(exe).mtimeMs;
  const cached = envCache.get(exe);
  if (cached && cached.mtimeMs === mtimeMs) return cached.env;
  const env = await new Promise<BasaltEnv>((resolve, reject) =>
    execFile(exe, ['env'], (err, stdout) => {
      // 工具链找不到时退出码是 1，JSON 里有 error，照样解析
      try {
        resolve(JSON.parse(stdout) as BasaltEnv);
      } catch {
        reject(err ?? new Error(`${exe} env printed no JSON`));
      }
    }),
  );
  envCache.set(exe, { mtimeMs, env });
  return env;
}

/** 起哪个语言服务器：builtin 是 basalt 自己（basalt lsp），selfhost 是它旁边的 basalt-selfhost；没有那个文件时是 undefined */
export function serverExecutable(basalt: string): string | undefined {
  const which = vscode.workspace.getConfiguration('basalt').get<string>('languageServer', 'builtin');
  if (which !== 'selfhost') return basalt;
  const selfhost = path.join(path.dirname(basalt), process.platform === 'win32' ? 'basalt-selfhost.exe' : 'basalt-selfhost');
  return isFile(selfhost) ? selfhost : undefined;
}

export class BasaltClient implements vscode.Disposable {
  private client: LanguageClient | undefined;
  private readonly status = vscode.languages.createLanguageStatusItem('basalt.server', SELECTOR);

  constructor(private readonly output: vscode.LogOutputChannel) {
    this.status.name = 'basalt language server';
  }

  get languageClient(): LanguageClient | undefined {
    return this.client;
  }

  async start(): Promise<void> {
    if (!vscode.workspace.isTrusted) {
      this.status.text = 'basalt: restricted mode';
      this.status.severity = vscode.LanguageStatusSeverity.Warning;
      this.status.detail = 'Trust this folder to start basalt lsp';
      this.status.command = { title: 'Manage Trust', command: 'workbench.trust.manage' };
      return;
    }
    if (this.client) return;
    const exe = findExecutable();
    if (!exe) {
      this.status.text = 'basalt: not found';
      this.status.severity = vscode.LanguageStatusSeverity.Error;
      this.status.command = { title: 'Settings', command: 'workbench.action.openSettings', arguments: ['basalt.path'] };
      this.output.error('basalt executable not found: set basalt.path or put basalt on PATH');
      return;
    }
    const server = serverExecutable(exe);
    if (!server) {
      this.status.text = 'basalt: selfhost not found';
      this.status.severity = vscode.LanguageStatusSeverity.Error;
      this.status.command = { title: 'Settings', command: 'workbench.action.openSettings', arguments: ['basalt.languageServer'] };
      this.output.error(`basalt-selfhost not found next to ${exe}: build it (build.ps1 / build.sh) or set basalt.languageServer to builtin`);
      return;
    }
    const serverOptions: ServerOptions = { command: server, args: ['lsp'], options: { cwd: vscode.workspace.workspaceFolders?.[0]?.uri.fsPath } };
    const clientOptions: LanguageClientOptions = { documentSelector: SELECTOR, outputChannel: this.output, revealOutputChannelOn: RevealOutputChannelOn.Never };
    const c = new LanguageClient('basalt', 'basalt language server', serverOptions, clientOptions);
    c.onDidChangeState((e) => this.updateStatus(e.newState, server));
    this.client = c;
    try {
      await c.start();
    } catch (err) {
      this.output.error(`failed to start ${server} lsp: ${err}`);
      this.updateStatus(State.Stopped, server);
    }
  }

  async stop(): Promise<void> {
    const c = this.client;
    this.client = undefined;
    if (c && c.state !== State.Stopped) await c.stop();
  }

  async restart(): Promise<void> {
    await this.stop();
    await this.start();
  }

  dispose(): void {
    void this.stop();
    this.status.dispose();
  }

  private updateStatus(state: State, exe: string): void {
    this.status.detail = exe;
    this.status.command = { title: 'Restart', command: 'basalt.restartServer' };
    this.status.busy = state === State.Starting;
    this.status.severity = state === State.Stopped ? vscode.LanguageStatusSeverity.Warning : vscode.LanguageStatusSeverity.Information;
    this.status.text = state === State.Running ? 'basalt' : state === State.Starting ? 'basalt: starting' : 'basalt: stopped';
  }
}
