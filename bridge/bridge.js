#!/usr/bin/env node
// Walkie radio bridge: app ke ek channel ko asli radio (Baofeng waghaira) se jodta hai.
// Raspberry Pi / PC par chalta hai. Settings env variables se (README dekhein).
//
//   SERVER_URL=https://...onrender.com FREQ=146.500 PTT_MODE=serial SERIAL_PORT=/dev/ttyACM0 node bridge.js

const fs = require('fs');
const http = require('http');
const path = require('path');
const { exec } = require('child_process');
const { chromium } = require('playwright-core');

const env = process.env;
const num = (v, d) => (v === undefined || v === '' || isNaN(Number(v)) ? d : Number(v));
const cfg = {
  server: (env.SERVER_URL || 'https://rohitrot738-walkie.onrender.com').replace(/\/+$/, ''),
  freq: env.FREQ || '146.500',
  pin: env.PIN || '',
  voxDb: num(env.VOX_DB, -45), // radio ki awaaz is level (dBFS) se upar = koi bol raha hai
  voxHangMs: num(env.VOX_HANG_MS, 800), // itni der chup rahe to channel chhodo
  maxTxSec: num(env.MAX_TX_SEC, 60), // ek baar mein max bolne ka time (dono taraf)
  txTailMs: num(env.TX_TAIL_MS, 300), // channel chup hone ke baad radio PTT itni der aur dabaye rakho
  inputDevice: env.INPUT_DEVICE || '', // sound card ka naam (hissa bhi chalega), khaali = default
  outputDevice: env.OUTPUT_DEVICE || '',
  showLevel: env.SHOW_LEVEL === '1', // VOX_DB set karne ke liye har second level dikhao
  turn: env.TURN_URL ? { urls: env.TURN_URL, username: env.TURN_USER, credential: env.TURN_PASS } : null,
};
const pttMode = env.PTT_MODE || 'vox'; // vox | serial | cmd

const log = (...a) => console.log(new Date().toISOString().slice(11, 19), ...a);

// ---------- Radio PTT control ----------
function makePtt() {
  if (pttMode === 'serial') {
    // AIOC: DTR=1 + RTS=0 par PTT. Digirig / bahut se USB-serial: RTS=1 par PTT.
    const line = (env.PTT_LINE || 'rts').toLowerCase();
    if (!['rts', 'dtr'].includes(line)) throw new Error('PTT_LINE rts ya dtr hona chahiye');
    const other = line === 'rts' ? 'dtr' : 'rts';
    let SerialPort;
    try {
      ({ SerialPort } = require('serialport'));
    } catch {
      throw new Error('serialport package install nahi hua (npm install serialport)');
    }
    if (!env.SERIAL_PORT) throw new Error('PTT_MODE=serial ke liye SERIAL_PORT chahiye (jaise /dev/ttyACM0)');
    const port = new SerialPort({ path: env.SERIAL_PORT, baudRate: 9600 }, (e) => e && log('serial error:', e.message));
    const set = (on) => new Promise((r) => port.set({ [line]: on, [other]: false }, (e) => { if (e) log('serial error:', e.message); r(); }));
    port.on('open', () => set(false));
    return { set, close: () => set(false).then(() => port.close()) };
  }
  if (pttMode === 'cmd') {
    // Koi bhi command: GPIO (gpioset/pinctrl), CM108 tool, rigctl, etc.
    if (!env.PTT_ON_CMD || !env.PTT_OFF_CMD) throw new Error('PTT_MODE=cmd ke liye PTT_ON_CMD aur PTT_OFF_CMD chahiye');
    const run = (c) => new Promise((r) => exec(c, (e) => { if (e) log('PTT command error:', e.message); r(); }));
    return { set: (on) => run(on ? env.PTT_ON_CMD : env.PTT_OFF_CMD), close: () => run(env.PTT_OFF_CMD) };
  }
  if (pttMode !== 'vox') throw new Error('PTT_MODE vox, serial ya cmd hona chahiye');
  // vox: radio ka apna VOX awaaz sunkar transmit karega
  return { set: async () => {}, close: async () => {} };
}

function chromiumPath() {
  if (env.CHROMIUM_PATH) return env.CHROMIUM_PATH;
  for (const p of ['/usr/bin/chromium', '/usr/bin/chromium-browser', '/usr/bin/google-chrome']) {
    if (fs.existsSync(p)) return p;
  }
  return undefined; // playwright ka apna download kiya hua browser
}

// Page localhost se serve hota hai: mic sirf "secure" page par milta hai
function servePage() {
  const files = {
    '/': [path.join(__dirname, 'page.html'), 'text/html'],
    '/socket.io.min.js': [path.join(require.resolve('socket.io-client'), '../../../dist/socket.io.min.js'), 'application/javascript'],
  };
  const srv = http.createServer((req, res) => {
    const f = files[req.url.split('?')[0]];
    if (!f) { res.writeHead(404); res.end(); return; }
    res.writeHead(200, { 'Content-Type': f[1] });
    fs.createReadStream(f[0]).pipe(res);
  });
  return new Promise((r) => srv.listen(0, '127.0.0.1', () => r(srv)));
}

async function main() {
  const ptt = makePtt();
  const setPtt = async (on) => {
    log(on ? 'RADIO PTT ON  (channel -> radio)' : 'RADIO PTT OFF');
    await ptt.set(on);
  };

  const srv = await servePage();
  const args = ['--use-fake-ui-for-media-stream', '--autoplay-policy=no-user-gesture-required'];
  if (env.FAKE_AUDIO === '1') args.push('--use-fake-device-for-media-stream'); // test: mic ki jagah beep
  const browser = await chromium.launch({ executablePath: chromiumPath(), headless: env.HEADLESS !== '0', args });

  let stopping = false;
  const shutdown = async (code = 0) => {
    if (stopping) return;
    stopping = true;
    log('band ho raha hai...');
    try { await ptt.close(); } catch {}
    try { await browser.close(); } catch {}
    srv.close();
    process.exit(code);
  };
  process.on('SIGINT', () => shutdown(0));
  process.on('SIGTERM', () => shutdown(0));
  browser.on('disconnected', () => { if (!stopping) { log('browser band ho gaya'); shutdown(1); } });

  const context = await browser.newContext();
  const page = await context.newPage();
  await page.exposeFunction('radioPtt', (on) => setPtt(!!on));
  await page.exposeFunction('bridgeLog', (m) => log(m));
  await page.addInitScript((c) => { window.CFG = c; }, cfg);
  page.on('pageerror', (e) => log('page error:', e.message));
  page.on('crash', () => { log('page crash'); shutdown(1); });

  log(`bridge: ${cfg.server} @ ${cfg.freq} MHz${cfg.pin ? ' (PIN)' : ''}, PTT_MODE=${pttMode}`);
  await page.goto(`http://127.0.0.1:${srv.address().port}/`);
}

main().catch((e) => { log('error:', e.message); process.exit(1); });
