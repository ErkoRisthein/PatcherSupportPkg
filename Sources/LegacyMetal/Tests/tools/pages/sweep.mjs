// sweep.mjs <outdir> <list of addresses> <port of the page server> <Chromium app> [flags...]: a picture of each page (800x600, SCALE=1), in TABS tabs at a time; prints GPU errors from the log
import { spawn, execFileSync } from 'node:child_process'; import { mkdtempSync, rmSync, readFileSync, writeFileSync, mkdirSync } from 'node:fs'; import { tmpdir } from 'node:os';
const [outdir, list, pages, app, ...flags] = process.argv.slice(2), port = 9300 + Math.floor(Math.random() * 500), profile = mkdtempSync(tmpdir() + '/sweep-'), sleep = ms => new Promise(d => setTimeout(d, ms));
const SCALE = +(process.env.SCALE ?? 1), ZOOM = process.env.ZOOM, SETTLE = +(process.env.SETTLE ?? 60); mkdirSync(outdir, { recursive: true });
const urls = readFileSync(list, 'utf8').split('\n').filter(Boolean), name = u => u.replace(/[^\w.-]/g, '_') + '.png';
const bin = `${app}/Contents/MacOS/${execFileSync('defaults', ['read', `${app}/Contents/Info`, 'CFBundleExecutable']).toString().trim()}`;
const b = spawn(bin, [`--user-data-dir=${profile}`, `--remote-debugging-port=${port}`, '--no-first-run', '--no-default-browser-check', '--use-mock-keychain', '--window-size=900,800', '--mute-audio', '--disable-backgrounding-occluded-windows', '--disable-renderer-backgrounding', '--enable-logging=stderr', ...flags, 'about:blank'], { stdio: ['ignore', 'ignore', 'pipe'] });
let log = ''; b.stderr.on('data', d => log += d); const gpuPid = () => { try { return execFileSync('pgrep', ['-f', `type=gpu-process.*${profile}`]).toString().trim(); } catch { return '-'; } };
const connect = async u => { const s = new WebSocket(u), w = new Map(), on = new Map(); let id = 0; await new Promise(o => s.onopen = o);
  s.onmessage = e => { const m = JSON.parse(e.data); if (m.id) { w.get(m.id)?.(m.result ?? { error: m.error }); w.delete(m.id); } else on.get(m.method)?.(m.params); };
  return { ask: (method, params = {}) => new Promise(o => { w.set(++id, o); s.send(JSON.stringify({ id, method, params })); }), on }; };
const limit = (p, ms) => Promise.race([p, sleep(ms).then(() => null)]); let done = 0, late = 0, t0 = Date.now();
try { let t; for (let i = 0; i < 60 && !t; i++) { try { t = (await (await fetch(`http://127.0.0.1:${port}/json`)).json()).find(t => t.type === 'page'); } catch {} await sleep(300); }
  const tab = await connect(t.webSocketDebuggerUrl); const { ask, on } = tab; await ask('Page.enable'); await ask('Emulation.setDeviceMetricsOverride', { width: 800, height: 600, deviceScaleFactor: SCALE, mobile: false }); const pid = gpuPid();
  on.set('Page.javascriptDialogOpening', () => ask('Page.handleJavaScriptDialog', { accept: true }));
  for (const u of urls) { const loaded = new Promise(o => on.set('Page.loadEventFired', o)); await limit(ask('Page.navigate', { url: `http://127.0.0.1:${pages}/${u}` }), 5000); if (!await limit(loaded, 5000)) late++;
    if (ZOOM) await ask('Runtime.evaluate', { expression: `document.documentElement.style.zoom=${ZOOM}` });
    await limit(ask('Runtime.evaluate', { expression: `document.fonts.ready.then(() => new Promise(r => requestAnimationFrame(() => requestAnimationFrame(() => setTimeout(r, ${SETTLE})))))`, awaitPromise: true }), 3000);
    const shot = await limit(ask('Page.captureScreenshot', { format: 'png' }), 8000); if (shot?.data) { writeFileSync(`${outdir}/${name(u)}`, Buffer.from(shot.data, 'base64')); done++; } else console.log('NO PICTURE', u); }
  const now = gpuPid(); console.log(`${done} of ${urls.length} pages in ${((Date.now() - t0) / 1000).toFixed(0)} s, ${late} without a load event, GPU process ${pid === now ? 'the same all along' : `CHANGED ${pid} -> ${now}`}`);
} catch (e) { console.log('error', e.message); }
const bad = log.split('\n').filter(l => /ERROR|FATAL|exited|lost/.test(l) && /gpu|metal|dawn|graphite|skia|command buffer|exited|lost/i.test(l) && !/CONSOLE/.test(l)); console.log('GPU lines in the log:', bad.length, bad.slice(0, 5).map(l => l.slice(0, 220)).join('\n'));
b.kill(); await sleep(800); try { execFileSync('pkill', ['-f', profile]); } catch {} await sleep(400); rmSync(profile, { recursive: true, force: true }); process.exit(0);
