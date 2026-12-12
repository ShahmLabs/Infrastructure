// The server ships a prebuilt Svelte client. Patch only the known Chats effect
// and give the edited module a new URL because /assets is cached for a year.
const fs = require('node:fs');
const { createHash } = require('node:crypto');

function keepReading(body) {
    const screen = body?.parentElement;
    if (!screen?.classList.contains('default-chat-screen') || screen.scrollTop >= -1) return;
    const latest = () => body.firstElementChild?.querySelector('[data-chat-index]');
    const row = latest();
    if (!row) return;
    const { chatId, chatIndex } = row.dataset;
    const top = row.getBoundingClientRect().top - screen.getBoundingClientRect().top;
    const events = ['touchstart', 'pointerdown', 'wheel', 'keydown'];
    const observer = new ResizeObserver(restore);
    const timer = setTimeout(stop, 2000);
    function stop() {
        observer.disconnect();
        clearTimeout(timer);
        for (const event of events) document.removeEventListener(event, stop, true);
    }
    function restore() {
        if (!body.isConnected) return stop();
        const current = latest();
        if (!current) return;
        if (current.dataset.chatId !== chatId || current.dataset.chatIndex !== chatIndex) return stop();
        // The reversed scroller can clamp to zero between streaming text and
        // final Markdown. Recalculate against the original line after each layout.
        const delta = current.getBoundingClientRect().top - screen.getBoundingClientRect().top - top;
        if (Math.abs(delta) >= 1) screen.scrollTop += delta;
    }
    for (const event of events) document.addEventListener(event, stop, { capture: true, passive: true });
    observer.observe(body);
}

const html = fs.readFileSync('dist/index.html', 'utf8');
const entry = html.match(/src="(\/assets\/index-[\w-]+\.js)"/)?.[1];
if (!entry && html.includes('src="/assets/reading-')) return;
if (!entry) throw Error('PocketRisu entry not found');
const source = fs.readFileSync('dist' + entry, 'utf8');
const effect = 'v=0,y=null;Nc(()=>{n();let e=h();m();let r=a();if(r===y&&t.messages.length>v)';
if (source.split(effect).length !== 2 || !source.includes('c=t.currentCharacter.chats?.[t.currentCharacter.chatPage]'))
    throw Error('Unknown PocketRisu Chats build, keeping upstream client');

const patched = source.replace(effect, () => `v=0,y=null;
const webView = /Android/.test(navigator.userAgent) && /; wv\\)/.test(navigator.userAgent);
let wasStreaming = false;
${keepReading}
Nc(()=>{n();let e=h();
if (webView) {
    const character = t.currentCharacter;
    const streaming = !!character.chats?.[character.chatPage]?.isStreaming;
    if (wasStreaming && !streaming && a() === y && t.messages.length === v && !(O.db.autoScrollToNewMessage && O.db.alwaysScrollToNewMessage))
        keepReading(l);
    wasStreaming = streaming;
}
m();let r=a();if(r===y&&t.messages.length>v)`);
const digest = createHash('sha256').update(patched).digest('hex').slice(0, 16);
const url = '/assets/reading-' + digest + '.js';
fs.writeFileSync('dist' + url, patched);
fs.writeFileSync('dist/index.html.tmp', html.replace(entry, url));
fs.renameSync('dist/index.html.tmp', 'dist/index.html');
console.log('PocketRisu WebView scroll fix:', url);
