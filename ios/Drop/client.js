import { gcm } from '@noble/ciphers/aes';
import { sha256 } from '@noble/hashes/sha256';
import { bytesToHex, concatBytes, utf8ToBytes } from '@noble/hashes/utils';

const $ = id => document.getElementById(id);
const arabic = navigator.language.startsWith('ar');
const tr = (ar, en) => arabic ? ar : en;
if (!arabic) {
  document.documentElement.dir = 'ltr';
  document.documentElement.lang = 'en';
  document.querySelectorAll('[data-en]').forEach(node => node.textContent = node.dataset.en);
}
const key = Uint8Array.from(atob(location.hash.substring(1)), c => c.charCodeAt(0));
const chunkSize = 1024 * 1024;
const decoder = new TextDecoder();
const delay = ms => new Promise(resolve => setTimeout(resolve, ms));
const setStatus = message => $('status').textContent = message;
const error = err => setStatus(err.message);
let receiving = false;
let lastList = '';
let playing;
let destination;
const pending = new Map();
function showPending() {
  $('saved').hidden = pending.size === 0;
  $('pending').textContent = [...pending.keys()].join(' · ');
}
$('saved').onclick = async () => {
  try {
    for (const [name, confirmed] of [...pending]) {
      await send({ action: 'ack', name, confirmed });
      pending.delete(name);
    }
  } catch (err) { error(err); }
  finally { showPending(); }
};

async function send(request, payload = new Uint8Array()) {
  const nonce = crypto.getRandomValues(new Uint8Array(12));
  const data = concatBytes(utf8ToBytes(JSON.stringify(request) + '\n'), payload);
  const cipher = gcm(key, nonce, utf8ToBytes('request')).encrypt(data);
  const response = await fetch('exchange', {
    method: 'POST', headers: { 'Content-Type': 'application/octet-stream' },
    body: concatBytes(nonce, cipher), cache: 'no-store', credentials: 'omit'
  });
  if (!response.ok) throw new Error('HTTP ' + response.status);
  const sealed = new Uint8Array(await response.arrayBuffer());
  const result = gcm(key, sealed.slice(0, 12), nonce).decrypt(sealed.subarray(12));
  if (request.action === 'read') return result;
  const value = JSON.parse(decoder.decode(result));
  if (value.error) throw new Error(value.error);
  return value;
}

function progress(name, offset, size) {
  $('progress').value = size ? offset / size : 1;
  setStatus(name + ' · ' + Math.round($('progress').value * 100) + '%');
}

async function upload(file) {
  const name = file.webkitRelativePath || file.name;
  const hash = sha256.create();
  setStatus(tr('فحص الملف ', 'Hashing ') + name);
  for (let i = 0; i < file.size; i += chunkSize) {
    hash.update(new Uint8Array(await file.slice(i, i + chunkSize).arrayBuffer()));
  }
  const meta = { name, size: file.size, sha: bytesToHex(hash.digest()) };
  let failures = 0;
  let cursor;
  while (!cursor?.done) {
    try {
      if (!cursor) cursor = await send({ ...meta, action: 'begin' });
      if (!cursor.done) {
        const offset = cursor.offset;
        const block = new Uint8Array(await file.slice(offset, offset + chunkSize).arrayBuffer());
        cursor = await send({ ...meta, action: 'write', offset }, block);
      }
      progress(name, cursor.offset, file.size);
      failures = 0;
    } catch (err) {
      if (++failures > 5 || !(err instanceof TypeError)) throw err;
      cursor = null;
      await delay(1200 * failures);
    }
  }
  setStatus(tr('تم التحقق من ', 'Verified ') + name);
}

async function receive(file, play = false, auto = false) {
  if (receiving) return;
  receiving = true;
  let output;
  try {
    const parts = file.name.split('/');
    const leaf = parts.pop();
    if (!play && destination) {
      let parent = destination;
      for (const part of parts) parent = await parent.getDirectoryHandle(part, { create: true });
      const handle = await parent.getFileHandle(leaf, { create: true });
      output = await handle.createWritable();
    } else if (!play && !auto && window.showSaveFilePicker) {
      const handle = await window.showSaveFilePicker({ suggestedName: leaf });
      output = await handle.createWritable();
    }
    const { sha } = await send({ action: 'hash', name: file.name });
    const hash = sha256.create();
    const chunks = [];
    let failures = 0;
    let offset = 0;
    while (offset < file.size) {
      let data;
      try {
        data = await send({ action: 'read', name: file.name, offset });
        failures = 0;
      } catch (err) {
        if (++failures > 5) throw err;
        await delay(1200 * failures);
        continue;
      }
      if (!data.length || offset + data.length > file.size) throw new Error('Invalid length');
      hash.update(data);
      if (output) await output.write(data);
      else chunks.push(data);
      offset += data.length;
      progress(file.name, offset, file.size);
    }
    if (bytesToHex(hash.digest()) !== sha) throw new Error('SHA-256 mismatch');
    const written = Boolean(output);
    if (output) {
      await output.close();
      output = null;
    } else if (play) {
      const player = $('player');
      if (player.src) URL.revokeObjectURL(player.src);
      playing = file.name;
      player.hidden = false;
      player.src = URL.createObjectURL(new Blob(chunks, { type: /\.webm$/i.test(leaf) ? 'video/webm' : 'video/mp4' }));
      player.currentTime = file.time || 0;
      player.play().catch(() => {});
    } else {
      const a = document.createElement('a');
      a.href = URL.createObjectURL(new Blob(chunks));
      a.download = leaf;
      a.click();
      setTimeout(() => URL.revokeObjectURL(a.href), 60000);
    }
    if (!play) {
      // A browser download click can be blocked. Acknowledge a backup only after
      // a writable stream closes or the user confirms the files on disk.
      if (!written && file.backup) {
        pending.set(file.name, file.backup);
        showPending();
      }
      await send({ action: 'ack', name: file.name, confirmed: written ? file.backup : undefined });
    }
    setStatus(tr('تم التحقق من ', 'Verified ') + file.name);
  } finally {
    if (output) await output.abort().catch(() => {});
    receiving = false;
  }
}

function button(text, action) {
  const b = document.createElement('button');
  b.textContent = text;
  b.onclick = () => action().catch(error);
  return b;
}
async function update() {
  try {
    if (key.length !== 32) throw new Error('Session key missing');
    const state = await send({ action: 'state' });
    $('connection').textContent = tr('متصل · تشفير الملفات مفعّل', 'Connected · File encryption active');
    $('messages').textContent = state.messages.join('\n');
    const serialized = JSON.stringify(state.files);
    if (lastList !== serialized) {
      $('list').replaceChildren();
      for (const file of state.files) {
        const row = document.createElement('div');
        row.className = 'row';
        const title = document.createElement('span');
        title.textContent = file.name + ' · ' + (file.size / 1048576).toFixed(1) + ' MB';
        row.append(title, button(tr('تنزيل', 'Download'), () => receive(file)));
        if (/\.(mp4|mov|webm|m4v)$/i.test(file.name)) row.append(button(tr('تشغيل', 'Play'), () => receive(file, true)));
        $('list').append(row);
      }
      lastList = serialized;
    }
    const queued = state.files.find(file => file.auto);
    if (queued && $('auto').checked && !receiving) {
      try { await receive(queued, false, true); }
      catch (err) { $('auto').checked = false; error(err); }
    }
  } catch {
    $('connection').textContent = tr('تحقق من الرابط وأعد فتح Waslora. جارٍ إعادة الاتصال…', 'Check the full link and reopen Waslora. Reconnecting…');
  } finally { setTimeout(update, 2500); }
}
let uploads = Promise.resolve();
function add(files) {
  for (const file of files) uploads = uploads.then(() => upload(file)).catch(error);
}
for (const id of ['files', 'folder']) $(id).onchange = event => { add(event.target.files); event.target.value = ''; };
$('drop').ondragover = event => { event.preventDefault(); $('drop').classList.add('active'); };
$('drop').ondragleave = () => $('drop').classList.remove('active');
$('drop').ondrop = event => { event.preventDefault(); $('drop').classList.remove('active'); add(event.dataTransfer.files); };
$('auto').onchange = async () => {
  if (!$('auto').checked || !window.showDirectoryPicker) return;
  $('auto').checked = false;
  try {
    destination = await window.showDirectoryPicker({ mode: 'readwrite' });
    $('auto').checked = true;
  } catch (err) { error(err); }
};
document.querySelector('form').onsubmit = async event => {
  event.preventDefault();
  try { await send({ action: 'message', text: $('message').value }); $('message').value = ''; }
  catch (err) { error(err); }
};
function savePlayback() {
  if (playing) send({ action: 'position', name: playing, seconds: $('player').currentTime }).catch(error);
}
$('player').onpause = savePlayback;
setInterval(() => { if (!$('player').paused) savePlayback(); }, 5000);
update();
