// raster.mjs <out.png> <Chromium app> [flags...]: page.html drawn by the browser, the whole page as a PNG; prints chrome://gpu's rasterization line
import { spawn, execFileSync } from 'node:child_process'; import { mkdtempSync, rmSync, readFileSync, writeFileSync } from 'node:fs'; import { tmpdir } from 'node:os';
const [out, app, ...flags] = process.argv.slice(2), port = 9300 + Math.floor(Math.random() * 500), profile = mkdtempSync(tmpdir() + '/raster-'), sleep = ms => new Promise(d => setTimeout(d, ms));
const bin = `${app}/Contents/MacOS/${execFileSync('defaults', ['read', `${app}/Contents/Info`, 'CFBundleExecutable']).toString().trim()}`;
const b = spawn(bin, [`--user-data-dir=${profile}`, `--remote-debugging-port=${port}`, '--no-first-run', '--no-default-browser-check', '--use-mock-keychain', '--window-size=1300,1000', '--enable-logging=stderr', ...flags, 'about:blank'], { stdio: ['ignore', 'ignore', 'pipe'] });
let log = ''; b.stderr.on('data', d => log += d);
try { let t; for (let i = 0; i < 60 && !t; i++) { try { t = (await (await fetch(`http://127.0.0.1:${port}/json`)).json()).find(t => t.type === 'page'); } catch {} await sleep(300); }
  const s = new WebSocket(t.webSocketDebuggerUrl), w = new Map(); let id = 0; await new Promise(o => s.onopen = o); s.onmessage = e => { const m = JSON.parse(e.data); w.get(m.id)?.(m.result ?? m.error); };
  const ask = (method, params = {}) => new Promise(o => { w.set(++id, o); s.send(JSON.stringify({ id, method, params })); });
  await ask('Page.navigate', { url: 'chrome://gpu' }); await sleep(3500);
  const text = `(() => { const out = []; const walk = n => { if (n.shadowRoot) walk(n.shadowRoot); for (const c of n.childNodes) { if (c.nodeType === 3) { const x = c.data.trim(); if (x) out.push(x); } else if (!['STYLE','SCRIPT'].includes(c.nodeName)) walk(c); } }; walk(document.body); const i = k => out[out.findIndex(l => l.startsWith(k)) + 1]; return ['Canvas','Rasterization','Skia Graphite','Compositing'].map(k => k + ': ' + i(k)).join(', '); })()`;
  console.log((await ask('Runtime.evaluate', { expression: text })).result?.value);
  await ask('Page.navigate', { url: new URL('page.html', import.meta.url).href }); await sleep(2500); const t0 = Date.now();
  const shot = await ask('Page.captureScreenshot', { format: 'png', captureBeyondViewport: true }); writeFileSync(out, Buffer.from(shot.data, 'base64')); console.log(out.split('/').pop(), 'taken in', Date.now() - t0, 'ms');
} catch (e) { console.log('error', e.message); }
const bad = log.split('\n').filter(l => /ERROR|FATAL|exited|lost/.test(l) && !/registration|gcm|DEPRECATED|policy|updater|trust_store|ssl/i.test(l)); console.log('log lines of interest:', bad.length, bad.slice(0, 4).map(l => l.slice(0, 200)).join('\n'));
b.kill(); await sleep(800); try { execFileSync('pkill', ['-f', profile]); } catch {} await sleep(400); rmSync(profile, { recursive: true, force: true }); process.exit(0);
