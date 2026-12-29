// 用一份插件副本和極小的測試套件驗收變異工具。原工作樹不被修改。
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawn, spawnSync } = require('node:child_process');
const { once } = require('node:events');
const { setTimeout: pause } = require('node:timers/promises');

const driver = 'guard-gaps-mutate.cjs';
const scripts = ['plugin-v2-b2-regression.cjs', 'plugin-v2-regression.cjs', 'plugin-v2-p4-regression.cjs'];
const js = 'command/Resources/JavaScript';
const setup = [
  "const test = require('node:test'), assert = require('node:assert/strict');",
  "const fs = require('node:fs'), path = require('node:path');",
  "const source = 'command/Resources/JavaScript';",
  "const copy = path.resolve(__dirname, '..', source);",
  // runner 用專案副本當 cwd，前兩套測試讀取所在目錄的上一層。
  "const changed = fs.readdirSync(source).filter(f => f.endsWith('.js')).some(f =>",
  "  !fs.readFileSync(path.join(copy, f)).equals(fs.readFileSync(path.join(source, f))));",
].join('\n');

function fixture(root, body) {
  const scratch = path.join(root, 'cache');
  fs.mkdirSync(scratch);
  fs.mkdirSync(path.join(root, 'scripts'));
  fs.cpSync(path.resolve(__dirname, '..', js), path.join(root, js), { recursive: true });
  fs.copyFileSync(path.join(__dirname, driver), path.join(root, 'scripts', driver));
  for (const file of scripts) {
    const script = file === scripts[0] ? setup + '\n' + body : "require('node:test')('other', () => {});";
    fs.writeFileSync(path.join(root, 'scripts', file), script);
  }
  const env = { ...process.env, TMPDIR: scratch, TMP: scratch, TEMP: scratch };
  delete env.NODE_TEST_CONTEXT;
  return { env, scratch };
}

function run(body, range = ['0', '1']) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'naki-harness-'));
  try {
    const { env, scratch } = fixture(root, body);
    const result = spawnSync(process.execPath, ['scripts/' + driver, '--from', range[0], '--to', range[1]],
      { cwd: root, env, encoding: 'utf8', timeout: 15000 });
    assert.ifError(result.error);
    assert.equal(result.signal, null);
    assert.deepEqual(fs.readdirSync(scratch), [], 'the driver must remove its private tree on every exit');
    return { code: result.status, log: result.stdout + result.stderr };
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
}

for (const [name, body] of [
  ['no summary', "if (changed) process.exit(17); test('one', () => {});"],
  ['terminated runner', "if (changed) process.kill(process.pid, 'SIGTERM'); test('one', () => {});"],
  ['setup error', "if (changed) throw new Error('setup'); test('one', () => {});"],
  ['missing test', "if (!changed) test('one', () => {});"],
  ['different test', "test(changed ? 'two' : 'one', () => {});"],
  ['skipped test', "test('one', { skip: changed }, () => {});"],
  ['no baseline', "process.exit(17);"],
  ['broken baseline', "test('one', () => assert.fail());"],
  ['surviving change', "test('one', () => {});"],
]) {
  test('mutation driver rejects ' + name, () => {
    const result = run(body);
    assert.equal(result.code, 1, result.log);
    assert.doesNotMatch(result.log, /KILLED/);
    assert.match(result.log, name === 'surviving change' ? /SURVIVED/ : name === 'broken baseline' ? /基線/ : /INVALID/);
  });
}

test('mutation driver counts a failure of the same test against changed input', () => {
  const result = run("test('one', () => assert.equal(changed, false));");
  assert.equal(result.code, 0, result.log);
  assert.match(result.log, /KILLED \(1 fail\)/);
  assert.match(result.log, /TOTAL 1\/1 killed/);
});

test('mutation driver rejects empty and invalid ranges', () => {
  for (const range of [['0', '0'], ['-1', '1'], ['a', '2']]) {
    const result = run("test('one', () => {});", range);
    assert.equal(result.code, 1, result.log);
    assert.match(result.log, /INVALID --from/);
  }
});

for (const [signal, code, stubborn] of [['SIGINT', 130, false], ['SIGTERM', 143, false], ['SIGTERM', 143, true]]) {
  test('mutation driver stops its ' + (stubborn ? 'unresponsive ' : '') + 'runner on ' + signal, async () => {
    const root = fs.mkdtempSync(path.join(os.tmpdir(), 'naki-signal-'));
    let proc, closed, timer;
    try {
      const ready = path.join(root, 'ready');
      const body = [
        stubborn ? "process.on('SIGTERM', () => {});" : "",
        "if (!changed) fs.writeFileSync('ready', String(process.pid));",
        "test('one', async () => {",
        "  if (!changed) {",
        "    await new Promise(resolve => setTimeout(resolve, 3000));",
        "    fs.writeFileSync('finished', 'runner was never stopped');",
        "  }",
        "  assert.equal(changed, false);",
        "});",
      ].join('\n');
      const { env, scratch } = fixture(root, body);
      proc = spawn(process.execPath, ['scripts/' + driver, '--from', '0', '--to', '1'],
        { cwd: root, env, stdio: ['ignore', 'pipe', 'pipe'] });
      closed = once(proc, 'close');
      let log = '';
      for (const stream of [proc.stdout, proc.stderr]) stream.on('data', data => { log += data; });
      const timeout = Date.now() + 5000;
      while (!fs.existsSync(ready) && proc.exitCode === null && Date.now() < timeout) await pause(15);
      assert.ok(fs.existsSync(ready), log);
      assert.ok(proc.kill(signal));
      const [status, stopped] = await Promise.race([closed, new Promise((_, reject) => {
        timer = setTimeout(() => reject(new Error('did not stop after ' + signal)), 5000);
      })]);
      assert.equal(stopped, null, log);
      assert.equal(status, code, log);
      assert.doesNotMatch(log, /KILLED|TOTAL/);
      assert.equal(fs.existsSync(path.join(root, 'finished')), false, 'the active runner must be stopped');
      assert.deepEqual(fs.readdirSync(scratch), []);
    } finally {
      clearTimeout(timer);
      if (proc && proc.exitCode === null && proc.signalCode === null) {
        proc.kill('SIGKILL');
        await closed;
      }
      fs.rmSync(root, { recursive: true, force: true });
    }
  });
}
