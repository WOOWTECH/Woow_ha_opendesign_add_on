import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtemp, readFile, rm, writeFile, chmod } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import test from 'node:test';

// 0.2.20: the optional anthropic_api_key / openrouter_api_key add-on options. These tests run
// the launcher's own code (provider_key and the agent-defaults step) with a stub in place of
// the agent-defaults script and without su-exec; tests/validate.py pins where the keys are
// exported and unset around the supervised children.
const launcher = await readFile(new URL('../rootfs/usr/local/bin/ha-opendesign', import.meta.url), 'utf8');

const providerKeyStart = launcher.indexOf('provider_key() {');
const providerKeyEnd = launcher.indexOf('\n}\n', providerKeyStart) + 3;
const providerKey = launcher.slice(providerKeyStart, providerKeyEnd);
const stepStart = launcher.indexOf('anthropic_api_key=$(provider_key anthropic_api_key)');
const stepEnd = launcher.indexOf('\n# Native restore can return private CLI files');

async function withDir(fn) {
  const dir = await mkdtemp(path.join(tmpdir(), 'ha-opendesign-keys-'));
  try {
    return await fn(dir);
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
}

function readKey(optionsFile, key) {
  const harness = `set -Eeuo pipefail\nOPTIONS_FILE="$1"\n${providerKey}\nprintf '[%s]' "$(provider_key "$2")"`;
  return spawnSync('bash', ['-c', harness, 'launcher-test', optionsFile, key], { encoding: 'utf8' });
}

test('provider_key reads a trimmed key and nothing otherwise, never printing a value', async () => {
  assert.ok(providerKeyStart >= 0 && providerKeyEnd > providerKeyStart);
  await withDir(async (dir) => {
    const options = path.join(dir, 'options.json');
    const cases = [
      [null, 'anthropic_api_key', '[]'],
      ['{not json', 'anthropic_api_key', '[]'],
      ['[]', 'anthropic_api_key', '[]'],
      ['{}', 'anthropic_api_key', '[]'],
      ['{"anthropic_api_key": ""}', 'anthropic_api_key', '[]'],
      ['{"anthropic_api_key": 12345}', 'anthropic_api_key', '[]'],
      ['{"anthropic_api_key": "  sk-ant-value  "}', 'anthropic_api_key', '[sk-ant-value]'],
      ['{"openrouter_api_key": "sk-or-value", "anthropic_api_key": ""}', 'openrouter_api_key', '[sk-or-value]'],
    ];
    for (const [content, key, expected] of cases) {
      await rm(options, { force: true });
      if (content !== null) await writeFile(options, content);
      const result = readKey(options, key);
      assert.equal(result.status, 0, result.stderr);
      assert.equal(result.stdout, expected, `options ${content}`);
      assert.equal(result.stderr, '');
    }
    await writeFile(options, JSON.stringify({ openrouter_api_key: 'sk-or SECRET-PART' }));
    const refused = readKey(options, 'openrouter_api_key');
    assert.equal(refused.status, 0, refused.stderr);
    assert.equal(refused.stdout, '[]');
    assert.match(refused.stderr, /ignoring openrouter_api_key: it contains spaces or control characters/);
    assert.doesNotMatch(refused.stderr, /SECRET-PART/);
  });
});

async function runStep(dir, options, { state = false } = {}) {
  const data = path.join(dir, 'data');
  await rm(data, { recursive: true, force: true });
  await (await import('node:fs/promises')).mkdir(data, { recursive: true });
  if (state) await writeFile(path.join(data, '.woow-agent-defaults.json'), '{}\n');
  const optionsFile = path.join(dir, 'options.json');
  await writeFile(optionsFile, JSON.stringify(options));
  const record = path.join(dir, 'record.json');
  await rm(record, { force: true });
  const stub = path.join(dir, 'agent-defaults-stub.py');
  await writeFile(stub, [
    'import json, os, sys',
    'keys = ("ANTHROPIC_API_KEY", "OPENROUTER_API_KEY", "SUPERVISOR_TOKEN", "HASSIO_TOKEN")',
    'env = {k: os.environ[k] for k in keys if k in os.environ}',
    'env.update({k: v for k, v in os.environ.items() if k.startswith("OD_")})',
    `json.dump(env, open(${JSON.stringify(record)}, "w"))`,
    '',
  ].join('\n'));
  await chmod(stub, 0o644);
  assert.ok(stepStart > providerKeyEnd && stepEnd > stepStart);
  const step = launcher.slice(stepStart, stepEnd)
    .replace('su-exec open-design:open-design ', '')
    .replace('/usr/local/libexec/ha-opendesign-agent-defaults.py', stub);
  assert.notEqual(step, launcher.slice(stepStart, stepEnd));
  const harness = [
    'set -Eeuo pipefail',
    `DATA_DIR=${JSON.stringify(data)}`,
    `OPTIONS_FILE=${JSON.stringify(optionsFile)}`,
    providerKey,
    step,
    // The keys must not leak out of the agent-defaults subshell into the launcher.
    'env | grep -E "^(ANTHROPIC|OPENROUTER)_API_KEY=" && exit 70',
    'printf "%s|%s" "$anthropic_api_key" "$openrouter_api_key"',
  ].join('\n');
  const result = spawnSync('bash', ['-c', harness], {
    encoding: 'utf8',
    env: { PATH: process.env.PATH, SUPERVISOR_TOKEN: 'sv-secret', HASSIO_TOKEN: 'sv-secret' },
  });
  let recorded = null;
  try {
    recorded = JSON.parse(await readFile(record, 'utf8'));
  } catch {
    recorded = null;
  }
  return { result, recorded };
}

test('agent defaults run only once a key is set, with only the keys that are set', async () => {
  await withDir(async (dir) => {
    const none = await runStep(dir, {});
    assert.equal(none.result.status, 0, none.result.stderr);
    assert.equal(none.recorded, null, 'never-configured install must not be touched');
    assert.equal(none.result.stdout, '|');

    const emptyKeys = await runStep(dir, { anthropic_api_key: '', openrouter_api_key: '' });
    assert.equal(emptyKeys.result.status, 0, emptyKeys.result.stderr);
    assert.equal(emptyKeys.recorded, null, 'empty options are no keys');

    const openrouter = await runStep(dir, { anthropic_api_key: '', openrouter_api_key: 'sk-or-value' });
    assert.equal(openrouter.result.status, 0, openrouter.result.stderr);
    assert.deepEqual(openrouter.recorded, {
      OPENROUTER_API_KEY: 'sk-or-value',
      OD_DATA_PATH: path.join(dir, 'data'),
      OD_HOME_PATH: path.join(dir, 'data', 'home'),
      OD_DEFAULT_AGENT: 'auto',
      OD_OPENCODE_MODEL: 'openrouter/openai/gpt-5-mini',
    });
    assert.equal(openrouter.result.stdout, '|sk-or-value', 'the values stay available for the children');

    const both = await runStep(dir, { anthropic_api_key: 'sk-ant-value', openrouter_api_key: 'sk-or-value' });
    assert.equal(both.recorded.ANTHROPIC_API_KEY, 'sk-ant-value');
    assert.equal(both.recorded.OPENROUTER_API_KEY, 'sk-or-value');
    assert.equal(both.recorded.SUPERVISOR_TOKEN, undefined);
    assert.equal(both.recorded.HASSIO_TOKEN, undefined);

    // Key cleared after it was set: the state file keeps the step running so the script can
    // put Claude back, and it then sees no key.
    const cleared = await runStep(dir, {}, { state: true });
    assert.equal(cleared.result.status, 0, cleared.result.stderr);
    assert.equal(cleared.recorded?.OD_DEFAULT_AGENT, 'auto');
    assert.equal(cleared.recorded.ANTHROPIC_API_KEY, undefined);
    assert.equal(cleared.recorded.OPENROUTER_API_KEY, undefined);
  });
});

test('a failing agent-defaults step never stops the start', async () => {
  await withDir(async (dir) => {
    const optionsFile = path.join(dir, 'options.json');
    await writeFile(optionsFile, JSON.stringify({ openrouter_api_key: 'sk-or-value' }));
    const step = launcher.slice(stepStart, stepEnd)
      .replace('su-exec open-design:open-design ', '')
      .replace('python3 -I /usr/local/libexec/ha-opendesign-agent-defaults.py', 'false');
    const harness = `set -Eeuo pipefail\nDATA_DIR=${JSON.stringify(dir)}\nOPTIONS_FILE=${JSON.stringify(optionsFile)}\n${providerKey}\n${step}\necho started`;
    const result = spawnSync('bash', ['-c', harness], { encoding: 'utf8' });
    assert.equal(result.status, 0, result.stderr);
    assert.match(result.stdout, /started/);
    assert.match(result.stderr, /could not apply the default agent; OpenDesign keeps its current one/);
  });
});
