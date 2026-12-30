// khronos.mjs <Chromium app> <low-power | high-performance> <out file> <pattern> [flags...]: the Khronos WebGL 2 pages (repos/webgl-khronos) whose path
// matches the pattern, one after another in a fresh browser with its sandbox on. One line per page: PASS, FAIL with its first failed checks, TIMEOUT.
// The deqp pages and our own (sdk/tests/extra) count only if the pattern names their folder. Pages already in the out file are skipped, so it can go on where it stopped.
import { spawn } from 'node:child_process';
import { createServer } from 'node:http';
import { appendFileSync, existsSync, mkdtempSync, readFileSync, readdirSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = fileURLToPath(new URL('../repos/webgl-khronos/sdk/tests/', import.meta.url));
const [app, gpu, out, pattern, ...flags] = process.argv.slice(2);
const sleep = ms => new Promise(done => setTimeout(done, ms)), secondsPerPage = 90, pagesPerBrowser = 150, shownFailures = Number(process.env.FAILURES ?? 3);

const listed = (folder, list = '00_test_list.txt') => readFileSync(join(root, folder, list), 'utf8').split('\n').flatMap(line => {
  const name = line.replace(/\/\/.*|#.*/, '').trim().split(/\s+/).filter(word => !/^(--.*|\d+\.\d+(\.\d+)?)$/.test(word))[0];
  if (!name) return [];
  return name.endsWith('.txt') ? listed(join(folder, name, '..'), name.split('/').pop()) : [join(folder, name)];
});
const finished = existsSync(out) ? readFileSync(out, 'utf8') : '';
const pages = ['conformance2', 'deqp', 'extra'].filter(folder => existsSync(join(root, folder)) && (folder === 'conformance2' || pattern.includes(folder))).flatMap(folder => listed(folder)).filter(page => new RegExp(pattern).test(page) && !finished.includes(` ${page}\n`) && !finished.includes(` ${page}:`));

const types = { html: 'text/html', js: 'text/javascript', css: 'text/css', png: 'image/png', jpg: 'image/jpeg', svg: 'image/svg+xml', mp4: 'video/mp4', webm: 'video/webm' };
const server = createServer((request, answer) => {
  const path = decodeURIComponent(request.url.slice(1).split('?')[0]);
  try { const body = readFileSync(root + path); answer.setHeader('content-type', types[path.split('.').pop()] ?? 'application/octet-stream'); answer.end(body); }
  catch { answer.statusCode = 404; answer.end(); }
}).listen(0, '127.0.0.1');
await new Promise(ready => server.on('listening', ready));

const harness = `window.khronos = { passed: 0, failed: [], done: false };
window.webglTestHarness = { reportResults: (url, success, message, skipped) => { if (success || skipped) khronos.passed++; else khronos.failed.push(message); }, notifyFinished: () => { khronos.done = true; } };
for (const Canvas of [HTMLCanvasElement, window.OffscreenCanvas]) { const original = Canvas.prototype.getContext;
  Canvas.prototype.getContext = function (kind, options) { return /webgl/.test(kind) ? original.call(this, kind, { ...options, powerPreference: '${gpu}' }) : original.apply(this, arguments); }; }`;

async function browser() {
  const profile = mkdtempSync(join(tmpdir(), 'khronos-')), port = 9300 + Math.floor(Math.random() * 500);
  const program = readdirSync(join(app, 'Contents/MacOS'))[0];
  const running = spawn(join(app, 'Contents/MacOS', program), [`--user-data-dir=${profile}`, `--remote-debugging-port=${port}`, '--no-first-run', '--no-default-browser-check',
    '--use-mock-keychain', '--window-size=1000,800', '--autoplay-policy=no-user-gesture-required',
    '--disable-domain-blocking-for-3d-apis',  // as Chromium's own test runner: a page that loses its context, by asking for 1 GB, would block all after it
    ...flags, 'about:blank'], { stdio: 'ignore' });
  let target;
  for (let i = 0; i < 100 && !target; i++) { await sleep(300); try { target = (await (await fetch(`http://127.0.0.1:${port}/json`)).json()).find(t => t.type === 'page'); } catch {} }
  const socket = new WebSocket(target.webSocketDebuggerUrl), waiting = new Map();
  let id = 0;
  await new Promise(open => socket.onopen = open);
  socket.onmessage = event => { const message = JSON.parse(event.data); waiting.get(message.id)?.(message); waiting.delete(message.id); };
  const ask = (method, params = {}) => Promise.race([new Promise(answer => { waiting.set(++id, answer); socket.send(JSON.stringify({ id, method, params })); }), sleep(15000).then(() => ({}))]);
  const evaluate = async expression => (await ask('Runtime.evaluate', { expression, returnByValue: true })).result?.result?.value;
  await ask('Page.enable'); await ask('Page.addScriptToEvaluateOnNewDocument', { source: harness });
  return { ask, evaluate, close: async () => { running.kill(); await sleep(1500); rmSync(profile, { recursive: true, force: true, maxRetries: 5, retryDelay: 500 }); } };
}

const count = { PASS: 0, FAIL: 0, TIMEOUT: 0 };
let open = null, used = 0;
for (const page of pages) {
  if (!open || used++ >= pagesPerBrowser) { await open?.close(); open = await browser(); used = 0; }
  await open.ask('Page.navigate', { url: `http://127.0.0.1:${server.address().port}/${page}?webglVersion=2` });
  const start = Date.now();
  let state;
  do { await sleep(100); state = await open.evaluate(`window.khronos && { ...khronos, failed: khronos.failed.slice(0, ${shownFailures}), failures: khronos.failed.length, here: location.pathname }`); }
  while (!(state?.done && state.here === `/${page}`) && Date.now() - start < secondsPerPage * 1000);
  const result = !state?.done ? 'TIMEOUT' : state.failures ? 'FAIL' : 'PASS';
  count[result]++;
  appendFileSync(out, `${result} ${page}${result === 'PASS' ? '' : `: ${state?.failures ?? '?'} of ${(state?.passed ?? 0) + (state?.failures ?? 0)} checks failed: ${(state?.failed ?? []).join(' | ').replaceAll('\n', ' ').slice(0, 100 * shownFailures)}`}\n`);
  if (result === 'TIMEOUT') { await open.close(); open = null; }
}
await open?.close(); server.close();
console.log(`${gpu}: ${JSON.stringify(count)} of ${pages.length} pages`);
process.exit(0);
