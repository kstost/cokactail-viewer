// Injected before the host's page loads, ahead of the page scripts the Mac app uses
// (build.ps1 takes those from the Swift sources, so both apps run the same ones).
// Those scripts talk to WebKit's message handlers; this gives them the same interface on
// top of WebView2's.
(() => {
  if (window.top !== window || !window.chrome?.webview) return;
  const webview = window.chrome.webview;
  const handler = name => ({ postMessage: body => webview.postMessage({ name, body }) });
  const waiting = new Map();
  let serial = 0;
  webview.addEventListener('message', ({ data }) => {
    const reply = waiting.get(data?.id);
    if (!reply) return;
    waiting.delete(data.id);
    if (typeof data.text === 'string') reply.resolve(data.text);
    else reply.reject(new DOMException('Clipboard read refused', 'NotAllowedError'));
  });
  window.webkit = {
    messageHandlers: {
      trvState: handler('trvState'),
      trvClipboard: handler('trvClipboard'),
      trvStats: handler('trvStats'),
      trvClipboardRead: {
        postMessage: () => new Promise((resolve, reject) => {
          const id = ++serial;
          waiting.set(id, { resolve, reject });
          webview.postMessage({ name: 'trvClipboardRead', body: { id } });
        }),
      },
    },
  };

  // The Mac app takes the playout-delay extension out of the offer because WebKit can stop
  // showing frames with it. Chromium does not have that fault and the extension keeps the
  // delay low, so the original fetch is put back after the monitor has wrapped it.
  const { fetch } = window;
  /*STREAM_MONITOR*/
  window.fetch = fetch;
  window.webkit.messageHandlers.trvStats.postMessage({ line: 'playout-delay extension kept (Chromium)' });

  /*CLIPBOARD*/

  document.addEventListener('DOMContentLoaded', () => {
    /*STATE*/
  });
})();
