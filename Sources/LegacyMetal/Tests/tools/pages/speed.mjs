// speed.mjs <Chromium app> [flags...]: scrolling a long page, a 2D canvas with 3000 shapes, one with 400 shadowed texts; 8 s each
import { spawn, execFileSync } from 'node:child_process'; import { mkdtempSync, rmSync } from 'node:fs'; import { tmpdir } from 'node:os';
const [app, ...flags] = process.argv.slice(2), port = 9300 + Math.floor(Math.random() * 500), profile = mkdtempSync(tmpdir() + '/speed-'), sleep = ms => new Promise(d => setTimeout(d, ms));
const bin = `${app}/Contents/MacOS/${execFileSync('defaults', ['read', `${app}/Contents/Info`, 'CFBundleExecutable']).toString().trim()}`;
const b = spawn(bin, [`--user-data-dir=${profile}`, `--remote-debugging-port=${port}`, '--no-first-run', '--no-default-browser-check', '--use-mock-keychain', '--window-size=1300,1000', '--window-position=40,40', '--disable-backgrounding-occluded-windows', ...flags, 'about:blank'], { stdio: 'ignore' });
const cpu = () => { const l = execFileSync('ps', ['-Ao', 'time,command']).toString().split('\n').filter(l => l.includes(profile)); return l.reduce((s, x) => { const m = x.trim().match(/^(\d+):(\d+\.\d+)/); return s + (m ? m[1] * 60 + +m[2] : 0); }, 0); };
try { let t; for (let i = 0; i < 60 && !t; i++) { try { t = (await (await fetch(`http://127.0.0.1:${port}/json`)).json()).find(t => t.type === 'page'); } catch {} await sleep(300); }
  const s = new WebSocket(t.webSocketDebuggerUrl), w = new Map(); let id = 0; await new Promise(o => s.onopen = o); s.onmessage = e => { const m = JSON.parse(e.data); w.get(m.id)?.(m.result ?? m.error); };
  const ask = (method, params = {}) => new Promise(o => { w.set(++id, o); s.send(JSON.stringify({ id, method, params })); });
  for (const mode of ['scroll', 'canvas', 'text']) { await ask('Page.navigate', { url: 'about:blank' }); await sleep(300); const c0 = cpu(), t0 = Date.now(); await ask('Page.navigate', { url: new URL('speed.html', import.meta.url).href + '#' + mode }); let r = '';
    for (let i = 0; i < 60 && !r.startsWith('done'); i++) { await sleep(400); r = (await ask('Runtime.evaluate', { expression: 'document.title' })).result?.value ?? ''; }
    console.log(mode.padEnd(7), r.slice(5), `| processor ${((cpu() - c0) / (Date.now() - t0) * 100000).toFixed(0)}%`); }
} catch (e) { console.log('error', e.message); } b.kill(); await sleep(800); try { execFileSync('pkill', ['-f', profile]); } catch {} await sleep(400); rmSync(profile, { recursive: true, force: true }); process.exit(0);
