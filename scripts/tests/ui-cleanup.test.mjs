// Node harness for Onlymusic/Scripts/ui-cleanup.js (docs/USERSCRIPTS.md §4).
// Run: node scripts/tests/ui-cleanup.test.mjs Onlymusic/Scripts/ui-cleanup.js
import fs from 'node:fs';
import vm from 'node:vm';
import assert from 'node:assert/strict';

const messages = [];
const head = { children: [], appendChild(el) { el.parentNode = this; this.children.push(el); } };

function makeNode(tag, text, attrs = {}) {
  return {
    tagName: tag.toUpperCase(),
    textContent: text,
    isConnected: true,
    attrs: { ...attrs },
    getAttribute(k) { return k in this.attrs ? this.attrs[k] : null; },
    setAttribute(k, v) { this.attrs[k] = String(v); },
    querySelectorAll() { return []; },
  };
}

const nodes = [
  makeNode('button', 'Open in app'),
  makeNode('a', 'Get YouTube Music Premium'),
  makeNode('a', 'My playlist'),
  makeNode('ytmusic-guide-entry-renderer', 'Get YouTube Music Premium'),
  makeNode('button', 'Open in app', { 'aria-label': 'Open in YouTube Music app' }),
];
// This node has already been checked in a previous sweep and must be skipped.
nodes[0].setAttribute('data-onlymusic-hidden', '1');

const document = {
  head,
  documentElement: {
    attrs: {},
    hasAttribute(k) { return k in this.attrs; },
    setAttribute(k, v) { this.attrs[k] = v; },
  },
  readyState: 'complete',
  getElementById(id) { return head.children.find((n) => n.id === id) || null; },
  createElement(tag) { return { tagName: tag.toUpperCase(), id: '', textContent: '' }; },
  querySelectorAll() { return nodes; },
  addEventListener() {},
};

globalThis.window = globalThis;
globalThis.location = { hostname: 'music.youtube.com' };
globalThis.document = document;
globalThis.MutationObserver = class { observe() {} };
globalThis.window.webkit = { messageHandlers: { onlymusic: { postMessage: (m) => messages.push(m) } } };

const code = fs.readFileSync(process.argv[2], 'utf8');
vm.runInThisContext(code, { filename: 'ui-cleanup.js' });

await new Promise((resolve) => setTimeout(resolve, 450));

assert.ok(messages.some((m) => m.type === 'scriptInstalled' && m.script === 'ui-cleanup' && m.version === '0.1.0'), 'scriptInstalled posted');
const style = head.children[0];
assert.ok(style && style.id === 'onlymusic-cleanup-style', 'style injected');
assert.ok(style.textContent.includes('ytmusic-mealbar-promo-renderer'), 'YTM promo selector present');
assert.ok(style.textContent.includes('[data-onlymusic-hidden="1"] { display: none !important; }'), 'hidden attr rule present');
assert.equal(document.documentElement.attrs.dark, '', 'html marked dark');

assert.equal(nodes[1].getAttribute('data-onlymusic-hidden'), '1', 'upsell anchor hidden');
assert.equal(nodes[3].getAttribute('data-onlymusic-hidden'), '1', 'upsell guide entry hidden');
assert.equal(nodes[4].getAttribute('data-onlymusic-hidden'), '1', 'aria Open in app button hidden');
assert.equal(nodes[2].getAttribute('data-onlymusic-hidden'), null, 'normal playlist link kept');

const again = [...head.children];
vm.runInThisContext(code, { filename: 'ui-cleanup.js' });
assert.equal(head.children.length, again.length, 'second run is idempotent');

console.log('ui-cleanup.js harness: all checks passed');
process.exit(0);
