// 集成测试的入口（照 vscode-clangd）：下载并起一个 VS Code，装上这个扩展、打开 test/fixtures，
// 在里面跑 extension.test.ts；两个语言服务器（builtin：C++ 的 basalt lsp，selfhost：basalt 写的 basalt-selfhost）各跑一遍。
import { runTests } from '@vscode/test-electron';
import Mocha = require('mocha');
import * as path from 'path';

// 在 VS Code 里跑：挂上测试文件交给 Mocha（basalt 用仓库的 build/<平台>-debug，先编好）
export async function run(): Promise<void> {
  const mocha = new Mocha({ ui: 'tdd', color: true, timeout: 60000 });
  mocha.addFile(path.resolve(__dirname, 'extension.test.js'));
  await new Promise<void>((resolve, reject) =>
    mocha.run((failures) => (failures ? reject(new Error(`${failures} tests failed`)) : resolve())),
  );
}

async function main(): Promise<void> {
  const root = path.resolve(__dirname, '../../..'); // out/tsc/test → editors/vscode
  const exe = path.resolve(root, '../../build', process.platform === 'win32' ? 'win-debug/basalt.exe' : 'linux-debug/basalt');
  const servers = process.env['BASALT_TEST_SERVER'] ? [process.env['BASALT_TEST_SERVER']] : ['builtin', 'selfhost'];
  for (const server of servers) {
    console.log(`== basalt.languageServer = ${server}`);
    await runTests({
      extensionDevelopmentPath: root,
      extensionTestsPath: __filename,
      launchArgs: [path.join(root, 'test', 'fixtures'), '--disable-extensions'],
      extensionTestsEnv: { BASALT_TEST_EXE: exe, BASALT_TEST_SERVER: server },
    });
  }
}

if (require.main === module) {
  main().catch((err) => {
    console.error(err);
    process.exit(1);
  });
}
