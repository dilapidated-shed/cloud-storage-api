import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { setTimeout } from 'node:timers/promises';

const [binary, directory, base, logFile] = process.argv.slice(2);
const environment = {
  ...process.env,
  GOOGLE_ACCESS_TOKEN: 'SECRET_TOKEN_VALUE',
  GOOGLE_DRIVE_API_BASE_URL: base + '/drive/v3/',
  GOOGLE_DRIVE_UPLOAD_BASE_URL: base + '/upload/drive/v3/',
};
const requests = () => fs.readFileSync(logFile, 'utf8').trim().split('\n').map(line => JSON.parse(line));
const sha256 = bytes => createHash('sha256').update(bytes).digest('hex');
const input = Buffer.from([0, 255, 10, 13, 1, 2, 65, 66, 10, 3]);
function fixture(name) {
  const media = path.join(directory, name);
  const state = media + '.receipt';
  const output = media + '.restored';
  fs.writeFileSync(media, input);
  return { media, state, output };
}
const publish = ({ media, state }, parent = 'PRIVATE') =>
  ['archive.put', '--parent', parent, '--media', media, '--state', state];
const restore = ({ state, output }) =>
  ['archive.restore', '--state', state, '--output', output];
function run(args, expectedError, env = environment) {
  const result = spawnSync(binary, args, { env, encoding: 'utf8', timeout: 5000 });
  assert.ifError(result.error);
  if (expectedError) {
    assert.equal(result.status, 2, result.stderr);
    assert.equal(result.stdout, '');
    assert.match(result.stderr, expectedError);
  } else {
    assert.equal(result.status, 0, result.stderr);
    return JSON.parse(result.stdout);
  }
}
const stored = ({ state }) => JSON.parse(fs.readFileSync(state));
const uploadPosts = id => requests().filter(value =>
  value.method === 'POST' && value.url.startsWith('/upload/') && JSON.parse(value.body).id === id);

const generic = fixture('session-binding.bin');
const metadata = generic.media + '.json';
fs.writeFileSync(metadata, '{"parents":["PRIVATE"]}');
const rawUpload = (...query) => [
  'files.create', '--query', 'fixture=restart-bindings', ...query,
  '--body', metadata, '--media', generic.media, '--session-file', generic.state,
];
run(rawUpload(), /upload interrupted/);
const beforeMismatches = requests().length;
fs.writeFileSync(generic.media, Buffer.alloc(input.length));
run(rawUpload(), /does not match the request and source bytes/);
fs.writeFileSync(generic.media, input);
fs.writeFileSync(metadata, '{"parents":["ANOTHER"]}');
run(rawUpload(), /does not match the request and source bytes/);
fs.writeFileSync(metadata, '{"parents":["PRIVATE"]}');
run(rawUpload('--query', 'supportsAllDrives=true'), /does not match the request and source bytes/);
run(rawUpload(), /does not match the request and source bytes/, {
  ...environment, GOOGLE_ACCESS_TOKEN: 'OTHER_FIXTURE_TOKEN',
});
assert.ok(requests().slice(beforeMismatches).every(value => value.method === 'GET'));

const clean = fixture('exact.bin');
const beforeDigestRejection = requests().length;
run([...publish(clean), '--sha256', '0'.repeat(64)], /expected SHA-256/);
assert.equal(requests().length, beforeDigestRejection);
assert.equal(fs.existsSync(clean.state), false);
const receipt = run([...publish(clean), '--sha256', sha256(input)]);
assert.equal(receipt.version, '1');
assert.equal(receipt.parent, 'PRIVATE');
assert.equal(receipt.sha256, sha256(input));
assert.equal(fs.statSync(clean.state).mode & 0o777, 0o600);
assert.deepEqual(run(publish(clean)), receipt);
assert.equal(uploadPosts(receipt.id).length, 1);
const renamed = clean.media + '.renamed';
fs.renameSync(clean.media, renamed);
assert.deepEqual(run(publish({ ...clean, media: renamed })), receipt);
fs.renameSync(renamed, clean.media);
fs.renameSync(clean.media, clean.media + '.hidden');
assert.deepEqual(run(restore(clean)), receipt);
assert.deepEqual(fs.readFileSync(clean.output), input);
assert.equal(fs.statSync(clean.output).mode & 0o777, 0o600);
run(restore(clean), /destination exists/);
assert.deepEqual(fs.readFileSync(clean.output), input);
run(restore({ ...clean, output: clean.output + '.other' }), /Drive account/, {
  ...environment, GOOGLE_ACCESS_TOKEN: 'OTHER_FIXTURE_TOKEN',
});
fs.renameSync(clean.media + '.hidden', clean.media);
run(publish(clean, 'OTHER'), /requested parent and source/);
fs.writeFileSync(clean.media, Buffer.alloc(input.length));
run(publish(clean), /requested parent and source/);
assert.equal(uploadPosts(receipt.id).length, 1);

for (const parent of ['DENIED', 'SHARED']) {
  const forbidden = fixture(parent + '.bin');
  const before = requests().length;
  run(publish(forbidden, parent), /expected writable private folder/);
  const after = requests().slice(before);
  assert.equal(after.some(value => value.method === 'POST' || value.url.includes('generateIds')), false);
  assert.equal(fs.existsSync(forbidden.state), false);
}
for (const [name, pattern] of [
  ['bad-parent.bin', /saved object and private parent/],
  ['bad-checksum.bin', /provider checksum/],
  ['bad-read.bin', /match the source bytes/],
  ['version-changed.bin', /changed during readback/],
]) {
  const f = fixture(name);
  run(publish(f), pattern);
  assert.equal(stored(f).version, '');
  run(restore(f), /requires a verified receipt/);
  assert.equal(fs.existsSync(f.output), false);
}

const unchecked = fixture('no-checksum.bin');
run(publish(unchecked));
run(restore(unchecked));
assert.deepEqual(fs.readFileSync(unchecked.output), input);

const lost = fixture('lost.bin');
run(publish(lost), /upload interrupted/);
const unverified = stored(lost);
assert.equal(unverified.version, '');
run(restore(lost), /requires a verified receipt/);
assert.equal(run(publish(lost)).id, unverified.id);
assert.equal(uploadPosts(unverified.id).length, 1);
run(restore(lost));
assert.deepEqual(fs.readFileSync(lost.output), input);

const expired = fixture('expire.bin');
run(publish(expired), /upload interrupted/);
const pending = stored(expired);
assert.equal(pending.version, '');
assert.equal(run(publish(expired)).id, pending.id);
assert.equal(uploadPosts(pending.id).length, 2);
run(restore(expired));
assert.deepEqual(fs.readFileSync(expired.output), input);

const slow = fixture('slow.bin');
const first = spawn(binary, publish(slow), { env: environment, stdio: ['ignore', 'ignore', 'inherit'] });
const completion = new Promise(resolve => first.once('close', resolve));
try {
  for (let attempt = 0; !fs.existsSync(slow.state) && attempt < 100; attempt++) await setTimeout(10);
  assert.ok(fs.existsSync(slow.state));
  run(publish(slow), /state is locked/);
  assert.equal(await completion, 0);
  assert.equal(uploadPosts(stored(slow).id).length, 1);
} finally {
  first.kill();
}
console.log('PASS: provider-bound archive publication and exact independent restore');
