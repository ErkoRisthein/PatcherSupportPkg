// browser-picture.mjs <out.png> <Chromium app> <page> [flags...]: a picture of the browser's window with the page, made with a throwaway profile.
// <page>: a file in this folder or a chrome:// address. LIBRARIES=<folder>: libraries of the same name come from there (sandbox off).
// SIZE=1100,800; WAIT=6 (seconds); prints the page's title and, for our pages, the line in the corner.
import { spawn, execFileSync } from 'node:child_process';
import { mkdtempSync, rmSync, readFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { fileURLToPath } from 'node:url';
const here = fileURLToPath(new URL('.', import.meta.url)), [out, app, page, ...flags] = process.argv.slice(2), { LIBRARIES, SIZE = '1100,800', WAIT = '6' } = process.env;
execFileSync('sh', ['-c', `[ -x '${here}windowid' ] || clang -fobjc-arc -framework AppKit '${here}windowid.m' -o '${here}windowid'`]);
const types = { html: 'text/html', js: 'text/javascript', css: 'text/css' }, pages = here;
const server = createServer((ask, answer) => { try { const file = ask.url.slice(1).split('?')[0]; const body = readFileSync(pages + file); answer.writeHead(200, { 'content-type': types[file.split('.').pop()] }); answer.end(body); } catch { answer.writeHead(404); answer.end(); } }).listen(0, '127.0.0.1');
await new Promise(ready => server.on('listening', ready));
const address = page.includes(':') ? page : `http://localhost:${server.address().port}/${page}`, port = 9300 + Math.floor(Math.random() * 500), profile = mkdtempSync(tmpdir() + '/browser-picture-');
const binary = `${app}/Contents/MacOS/${execFileSync('defaults', ['read', `${app}/Contents/Info`, 'CFBundleExecutable']).toString().trim()}`;
if (LIBRARIES) flags.push('--no-sandbox', '--test-type');  // --test-type: no yellow bar about the sandbox
const browser = spawn(binary, [`--user-data-dir=${profile}`, `--remote-debugging-port=${port}`, `--window-size=${SIZE}`, '--window-position=60,60', '--no-first-run', '--no-default-browser-check', '--use-mock-keychain', '--password-store=basic', '--force-dark-mode', ...flags, 'about:blank'],
  { env: { ...process.env, ...(LIBRARIES ? { DYLD_LIBRARY_PATH: LIBRARIES } : {}) }, stdio: 'ignore' });
const sleep = ms => new Promise(done => setTimeout(done, ms));
const target = async () => { for (let i = 0; i < 60; i++) { try { const t = (await (await fetch(`http://127.0.0.1:${port}/json`)).json()).find(t => t.type === 'page'); if (t) return t; } catch {} await sleep(300); } throw new Error('no answer from the browser'); };
try {
  const socket = new WebSocket((await target()).webSocketDebuggerUrl), waiting = new Map(); let id = 0; await new Promise(open => socket.onopen = open);
  socket.onmessage = event => { const answer = JSON.parse(event.data); waiting.get(answer.id)?.(answer); };
  const ask = (method, params) => new Promise(answered => { waiting.set(++id, answered); socket.send(JSON.stringify({ id, method, params })); });
  await ask('Page.navigate', { url: address }); await sleep(WAIT * 1000);
  const said = await ask('Runtime.evaluate', { expression: `document.title + ' | ' + (document.getElementById('info')?.innerText || '') + ' | ' + (document.getElementById('fail')?.innerText || '')` });
  execFileSync('osascript', ['-e', `tell application "System Events" to set frontmost of (first process whose unix id is ${browser.pid}) to true`]); await sleep(700);
  const window = execFileSync(here + 'windowid', [String(browser.pid)]).toString().trim(); execFileSync('screencapture', ['-x', '-o', '-l', window, out]);
  console.log(out, '|', said.result?.result?.value?.replace(/\n/g, ' / '));
} catch (error) { console.log('error:', error.message ?? error); }
browser.kill(); server.close(); await sleep(800); try { execFileSync('pkill', ['-f', profile]); } catch {} await sleep(400); rmSync(profile, { recursive: true, force: true }); process.exit(0);
