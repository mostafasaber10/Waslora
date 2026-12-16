'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const vm = require('node:vm');
const { randomBytes, createDecipheriv, webcrypto } = require('node:crypto');
const { spawn } = require('node:child_process');
const { once } = require('node:events');
const { createInterface } = require('node:readline');
const { setTimeout: sleep } = require('node:timers/promises');

async function exercise(location, folder) {
  const script = new URL('drop.js', location);
  assert.match(await (await fetch(location)).text(), /script src="drop.js"/);
  const code = await (await fetch(script)).text();
  assert.equal(code.replace(/\r/g, ''), fs.readFileSync(path.join(__dirname, '../Waslora/drop.js'), 'utf8').replace(/\r/g, ''));
  const key = Buffer.from(location.hash.slice(1), 'base64');
  const items = {};
  const node = () => ({
    children: [], classList: { add(){}, remove(){} },
    append(...children) { this.children.push(...children); },
    replaceChildren() { this.children = []; }, click() {}
  });
  const get = id => items[id] ??= node();
  const document = { documentElement: {}, getElementById: get, querySelector: get, querySelectorAll: () => [], createElement: node };
  const writes = [], reads = [], confirmed = [];
  let first, disconnected = false, downloaded, refresh;
  async function transport(route, options) {
    const body = Buffer.from(options.body);
    if (!first) first = body;
    const aes = createDecipheriv('aes-256-gcm', key, body.subarray(0, 12));
    aes.setAAD(Buffer.from('request'));
    aes.setAuthTag(body.subarray(-16));
    const request = Buffer.concat([aes.update(body.subarray(12, -16)), aes.final()]);
    const meta = JSON.parse(request.subarray(0, request.indexOf(10)).toString());
    const response = await fetch(new URL(route, location), options);
    if (meta.action === 'write') {
      writes.push(meta.offset);
      if (!disconnected) {
        await response.arrayBuffer();
        disconnected = true;
        throw new TypeError('Lost acknowledgement');
      }
    }
    if (meta.action === 'read') {
      reads.push(meta.offset);
      if (reads.length === 2) {
        await response.arrayBuffer();
        throw new TypeError('Lost response');
      }
    }
    if (meta.action === 'ack' && meta.confirmed) confirmed.push(meta.confirmed);
    return response;
  }
  vm.runInNewContext(code, {
    location, navigator: { language: 'en' }, document, crypto: webcrypto, fetch: transport,
    TextDecoder, TextEncoder, atob, TypeError, Blob, Uint8Array, Uint32Array, ArrayBuffer, DataView,
    window: {}, URL: { createObjectURL(blob) { downloaded = blob; return 'blob:mock'; }, revokeObjectURL(){} },
    setInterval() {}, setTimeout(fn, ms) {
      if (ms === 2500) refresh = fn;
      else if (ms < 60000) setTimeout(fn, 5);
    }
  });
  async function until(test) {
    for (let i = 0; i < 400 && !test(); i++) await sleep(25);
    assert.ok(test(), JSON.stringify([get('connection').textContent, get('status').textContent, writes, reads]));
  }
  await until(() => refresh && get('connection').textContent?.startsWith('Connected'));
  const post = body => fetch(new URL('exchange', location), {
    method:'POST', headers:{'Content-Type':'application/octet-stream'}, body
  });
  assert.equal((await post(first)).status, 403, 'Replay must be rejected');
  const bad = randomBytes(80);
  assert.equal((await post(bad)).status, 403, 'Unauthenticated data must be rejected');
  get('message').value = 'أهلاً من الكمبيوتر';
  await get('form').onsubmit({preventDefault(){}});
  const mb = 1024 * 1024;
  const original = randomBytes(2 * mb + 191);
  const file = Object.assign(new Blob([original]), { name: 'clip.mp4', webkitRelativePath: 'folder/clip.mp4' });
  get('drop').ondrop({ preventDefault(){}, dataTransfer: { files: [file] } });
  await until(() => get('status').textContent?.startsWith('Verified'));
  assert.deepEqual(writes, [0, mb, mb * 2]);
  assert.deepEqual(fs.readFileSync(path.join(folder, 'folder', 'clip.mp4')), original);
  await refresh();
  assert.match(get('messages').textContent, /أهلاً من الكمبيوتر/);
  await get('list').children[0].children[1].onclick();
  assert.deepEqual(reads, [0, mb, mb, mb * 2]);
  assert.deepEqual(Buffer.from(await downloaded.arrayBuffer()), original);
  assert.deepEqual(confirmed, []);
  await get('saved').onclick();
  assert.deepEqual(confirmed, ['test-id']);
  console.log('Drop passed: HTTP page, AES-GCM, replay rejection, messages, folder, interrupted upload and download, exact bytes, explicit backup acknowledgement.');
}

async function main() {
  const inbox = fs.mkdtempSync(path.join(os.tmpdir(), 'waslora-drop-'));
  const server = spawn(process.argv[2], [inbox], { stdio:['ignore','pipe','inherit'] });
  try {
    const lines = createInterface({input: server.stdout});
    const [address] = await once(lines, 'line', { signal: AbortSignal.timeout(12000) });
    await exercise(new URL(address), inbox);
  } finally {
    server.kill();
    fs.rmSync(inbox, { recursive: true, force: true });
  }
}
main().catch(error => { console.error(error); process.exitCode = 1; });
