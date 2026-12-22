// The script injected into the host's page, as build.ps1 puts it together.
// Run build.ps1 first, then: node --test windows/tests/page.test.mjs
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import vm from 'node:vm';

const script = readFileSync(new URL('../build/page.js', import.meta.url), 'utf8');

function load({ top = true } = {}) {
  const posted = [], listeners = {}, elements = { viewer: { hidden: true }, connection: {}, authForm: {} };
  let observer;
  const webview = {
    postMessage: message => posted.push(message),
    addEventListener: (type, listener) => { listeners.webview = listener; },
  };
  const originalFetch = () => {};
  class RTCPeerConnection extends EventTarget { createDataChannel() {} }
  const document = Object.assign(new EventTarget(), {
    getElementById: id => elements[id] ?? null, documentElement: {}, hasFocus: () => true,
  });
  const window = Object.assign(new EventTarget(), {
    chrome: { webview }, fetch: originalFetch, RTCPeerConnection, document, navigator: { clipboard: {} },
  });
  window.window = window;
  window.top = top ? window : {};
  Object.assign(window, {
    performance, setInterval: () => 0, setTimeout, Promise, Map, DOMException, console, AbortController,
    MutationObserver: class { constructor(callback) { observer = callback; } observe() {} },
  });
  vm.runInNewContext(script, window);
  return { window, document, posted, elements, originalFetch, changed: () => observer(), reply: data => listeners.webview({ data }) };
}
const plain = value => JSON.parse(JSON.stringify(value));
const states = page => plain(page.posted.filter(m => m.name === 'trvState').map(m => m.body));

test('does nothing in a frame', () => {
  const { window, posted } = load({ top: false });
  assert.equal(window.webkit, undefined);
  assert.equal(posted.length, 0);
});

test('reports the sign-in form and the remote screen', () => {
  const page = load();
  assert.deepEqual(states(page), []);
  page.document.dispatchEvent(new Event('DOMContentLoaded'));
  assert.deepEqual(states(page), [{ remote: false, login: true }]);
  page.elements.viewer.hidden = false;
  page.elements.authForm.hidden = true;
  page.changed();
  page.changed();
  assert.deepEqual(states(page).slice(1), [{ remote: true, login: false }]);
});

test('starts the stream monitor and leaves the offer alone', () => {
  const { window, posted, originalFetch } = load();
  assert.equal(window.fetch, originalFetch);
  assert.ok(posted.some(m => m.name === 'trvStats' && m.body.line.startsWith('monitor ready')));
});

test('clipboard goes through the app', async () => {
  const { window, posted, reply } = load();
  const { clipboard } = window.navigator;
  await clipboard.writeText('to this PC');
  assert.deepEqual(plain(posted.at(-1)), { name: 'trvClipboard', body: { text: 'to this PC' } });
  assert.equal(clipboard.read, undefined);

  const first = clipboard.readText(), second = clipboard.readText();
  const [a, b] = posted.slice(-2).map(m => m.body.id);
  assert.notEqual(a, b);
  reply({ id: 999, text: 'not asked for' });
  reply({ id: b, text: null });
  reply({ id: a, text: 'from this PC' });
  assert.equal(await first, 'from this PC');
  await assert.rejects(second, { name: 'NotAllowedError' });
});
