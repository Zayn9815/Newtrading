import Foundation

/// Passive WKUserScript (.atDocumentStart, forMainFrameOnly: true, WKContentWorld.page)
/// mirroring Quotex WebSocket traffic in strict FIFO wire order, capturing JS errors,
/// and reading throttled DOM pair/payout/expiry telemetry.
public enum QuotexBridgeScript {
    public static let handlerName = "qxTelemetryBridge"

    public static let source: String = #"""
    (function() {
      'use strict';
      if (window.__qxHooked) return;

      // 1. Skip OAuth / CAPTCHA / Cloudflare challenge domains and interstitials
      var host = (window.location && window.location.hostname ? window.location.hostname : '').toLowerCase();
      var path = (window.location && window.location.pathname ? window.location.pathname : '').toLowerCase();
      var skipSuffixes = [
        'google.com', 'gstatic.com', 'cloudflare.com',
        'hcaptcha.com', 'apple.com', 'recaptcha.net'
      ];
      for (var i = 0; i < skipSuffixes.length; i++) {
        var sfx = skipSuffixes[i];
        if (host === sfx || host.endsWith('.' + sfx)) {
          return;
        }
      }
      if (window.__cf_chl_opt || path.indexOf('/cdn-cgi/challenge-platform/') !== -1) {
        return;
      }

      var webkitRef = window.webkit;
      if (!webkitRef || !webkitRef.messageHandlers || !webkitRef.messageHandlers.qxTelemetryBridge) {
        return;
      }
      var bridge = webkitRef.messageHandlers.qxTelemetryBridge;
      var postNative = bridge.postMessage.bind(bridge);

      window.__qxHooked = true;

      function safePost(obj) {
        try {
          postNative(obj);
        } catch (_) {}
      }

      // Report successful hook installation
      safePost({ kind: 'hookStatus', installed: true, host: host });

      // 2. Binary conversion utilities (UTF-8 fatal decode + Base64 fallback)
      var utf8FatalDecoder = null;
      try { utf8FatalDecoder = new TextDecoder('utf-8', { fatal: true }); } catch (_) {}

      function bytesToBase64(uint8) {
        var chunk = 0x8000;
        var parts = [];
        for (var off = 0; off < uint8.length; off += chunk) {
          parts.push(String.fromCharCode.apply(null, uint8.subarray(off, off + chunk)));
        }
        return btoa(parts.join(''));
      }

      function normalizeSyncPayload(raw) {
        if (typeof raw === 'string') {
          return { isBinary: false, text: raw, base64: null, blob: null };
        }
        if (raw instanceof ArrayBuffer) {
          return { isBinary: true, bytes: new Uint8Array(raw).slice(), blob: null };
        }
        if (ArrayBuffer.isView(raw)) {
          return {
            isBinary: true,
            bytes: new Uint8Array(raw.buffer, raw.byteOffset, raw.byteLength).slice(),
            blob: null
          };
        }
        if (typeof Blob !== 'undefined' && raw instanceof Blob) {
          return { isBinary: true, bytes: null, blob: raw };
        }
        return { isBinary: false, text: String(raw), base64: null, blob: null };
      }

      // 3. Strict FIFO promise chain + 75ms micro-batcher
      var MAX_QUEUE = 200;
      var queuedCount = 0;
      var fifoChain = Promise.resolve();
      var pendingBatch = [];
      var batchTimer = null;

      function drainBatchNow() {
        if (batchTimer !== null) {
          clearTimeout(batchTimer);
          batchTimer = null;
        }
        if (pendingBatch.length === 0) return;
        var toSend = pendingBatch;
        pendingBatch = [];
        safePost({ kind: 'wsBatch', frames: toSend });
      }

      function scheduleBatchDrain() {
        if (batchTimer !== null) return;
        batchTimer = setTimeout(drainBatchNow, 75);
      }

      function shouldFlushImmediately(frame) {
        if (frame.isBinary) return true;
        var t = frame.text || '';
        return t.indexOf('45') === 0 || t.indexOf('46') === 0 ||
               t.indexOf('history') !== -1 || t.indexOf('candles') !== -1 ||
               t.indexOf('orders/closed') !== -1;
      }

      function enqueueFrame(socketId, seq, direction, rawData) {
        // Drop Engine.IO pure ping/pong ("2"/"3") before XPC
        if (typeof rawData === 'string') {
          var trimmed = rawData.trim();
          if (trimmed === '2' || trimmed === '3') {
            return;
          }
        }

        if (queuedCount >= MAX_QUEUE) {
          return;
        }
        queuedCount++;

        // Synchronous normalization BEFORE entering async chain (protects pooled ArrayBufferViews)
        var norm = normalizeSyncPayload(rawData);

        fifoChain = fifoChain.then(function() {
          if (norm.blob) {
            return norm.blob.arrayBuffer().then(function(buf) {
              return new Uint8Array(buf);
            });
          }
          return norm.bytes || null;
        }).then(function(bytes) {
          queuedCount = Math.max(0, queuedCount - 1);
          var frame = {
            socketId: socketId,
            seq: seq,
            direction: direction,
            isBinary: norm.isBinary,
            text: norm.isBinary ? null : norm.text,
            base64: null
          };
          if (norm.isBinary && bytes) {
            frame.base64 = bytesToBase64(bytes);
            if (utf8FatalDecoder) {
              try {
                frame.text = utf8FatalDecoder.decode(bytes);
              } catch (_) {
                frame.text = null;
              }
            }
          }
          pendingBatch.push(frame);
          if (shouldFlushImmediately(frame) || pendingBatch.length >= 25) {
            drainBatchNow();
          } else {
            scheduleBatchDrain();
          }
        }).catch(function(err) {
          queuedCount = Math.max(0, queuedCount - 1);
          reportJsError('ws_fifo', err);
        });
      }

      // 4. Passive WebSocket Proxy + OrigWS.prototype.send patch
      var OrigWS = window.WebSocket;
      if (typeof OrigWS === 'function') {
        var socketIds = new WeakMap();
        var seqBySocket = new WeakMap();
        var nextSocketId = 1;

        function ensureSocketId(ws) {
          var id = socketIds.get(ws);
          if (!id) {
            id = nextSocketId++;
            socketIds.set(ws, id);
            seqBySocket.set(ws, 0);
          }
          return id;
        }

        function nextSeq(ws) {
          var s = (seqBySocket.get(ws) || 0) + 1;
          seqBySocket.set(ws, s);
          return s;
        }

        function attachPassiveListeners(ws) {
          var id = ensureSocketId(ws);
          try {
            ws.addEventListener('message', function(evt) {
              enqueueFrame(id, nextSeq(ws), 'IN', evt.data);
            });
            ws.addEventListener('close', function() {
              enqueueFrame(id, nextSeq(ws), 'CLOSE', '');
            });
            ws.addEventListener('error', function() {
              enqueueFrame(id, nextSeq(ws), 'ERROR', '');
            });
          } catch (e) {
            reportJsError('ws_attach', e);
          }
        }

        var sendPatchedSym = Symbol('__qxSendPatched');
        if (OrigWS.prototype && !OrigWS.prototype[sendPatchedSym]) {
          var origSend = OrigWS.prototype.send;
          Object.defineProperty(OrigWS.prototype, sendPatchedSym, {
            value: true,
            enumerable: false,
            configurable: false
          });
          OrigWS.prototype.send = function(data) {
            try {
              var id = ensureSocketId(this);
              enqueueFrame(id, nextSeq(this), 'OUT', data);
            } catch (_) {}
            return origSend.apply(this, arguments);
          };
        }

        var ProxiedWS = new Proxy(OrigWS, {
          construct: function(target, args, newTarget) {
            var instance = (newTarget === ProxiedWS)
              ? Reflect.construct(target, args)
              : Reflect.construct(target, args, newTarget);
            attachPassiveListeners(instance);
            return instance;
          }
        });
        window.WebSocket = ProxiedWS;
      }

      // 5. JS Error Capture (re-entrancy guarded, rate-limited, max 512 chars)
      var inErrorReport = false;
      var errorWindowStart = Date.now();
      var errorCountInWindow = 0;

      function clampStr(v, maxLen) {
        try {
          var s = typeof v === 'string' ? v : String(v);
          return s.length > maxLen ? s.slice(0, maxLen) : s;
        } catch (_) {
          return '[unserializable]';
        }
      }

      function reportJsError(source, errOrMsg) {
        if (inErrorReport) return;
        var now = Date.now();
        if (now - errorWindowStart > 60000) {
          errorWindowStart = now;
          errorCountInWindow = 0;
        }
        if (errorCountInWindow >= 20) return;
        errorCountInWindow++;

        inErrorReport = true;
        try {
          var name = 'Error';
          var msg = '';
          var stack = '';
          if (errOrMsg && typeof errOrMsg === 'object') {
            name = clampStr(errOrMsg.name || 'Error', 64);
            msg = clampStr(errOrMsg.message || errOrMsg, 512);
            stack = clampStr(errOrMsg.stack || '', 512);
          } else {
            msg = clampStr(errOrMsg, 512);
          }
          safePost({ kind: 'jsError', source: source, name: name, message: msg, stack: stack });
        } finally {
          inErrorReport = false;
        }
      }

      window.addEventListener('error', function(evt) {
        reportJsError('window.onerror', evt.error || evt.message || 'Script error');
      });
      window.addEventListener('unhandledrejection', function(evt) {
        reportJsError('unhandledrejection', evt.reason || 'Unhandled promise rejection');
      });

      if (window.console && typeof window.console.error === 'function') {
        var origConsoleError = window.console.error;
        window.console.error = function() {
          try {
            var parts = [];
            for (var i = 0; i < Math.min(arguments.length, 4); i++) {
              parts.push(clampStr(arguments[i], 128));
            }
            reportJsError('console.error', parts.join(' '));
          } catch (_) {}
          return origConsoleError.apply(this, arguments);
        };
      }

      // 6. Deferred, Throttled DOM Telemetry Observer (active pair, payout %, expiry)
      var lastDomEmit = 0;
      var domTimer = null;

      function parseExpirySeconds(text) {
        if (!text) return null;
        var t = text.trim();
        var hm = t.match(/^(\d{1,2}):(\d{2})(?::(\d{2}))?$/);
        if (hm) {
          if (hm[3] !== undefined) {
            return parseInt(hm[1], 10) * 3600 + parseInt(hm[2], 10) * 60 + parseInt(hm[3], 10);
          }
          return parseInt(hm[1], 10) * 60 + parseInt(hm[2], 10);
        }
        var minMatch = t.match(/(\d+)\s*m/i);
        if (minMatch) return parseInt(minMatch[1], 10) * 60;
        return null;
      }

      function scrapeDomTelemetry() {
        try {
          var pairEl = document.querySelector(
            '[class*="asset-select__label"], [class*="tab__label"], [class*="current-symbol"], [data-test="asset-name"]'
          );
          var payoutCandidates = document.querySelectorAll(
            '[class*="profit-percent"], [class*="payout"], [class*="percent"], [data-test="payout"], [class*="asset-select"] span'
          );
          var expiryEl = document.querySelector(
            '[class*="input-control--time"] input, [class*="expiration"] [class*="value"], [data-test="expiration-time"]'
          );

          var pairText = pairEl ? (pairEl.textContent || '').trim() : null;
          var payoutNum = null;
          for (var i = 0; i < payoutCandidates.length; i++) {
            var txt = (payoutCandidates[i].textContent || '').trim();
            if (!txt || txt.length > 16) continue;
            var pm = txt.match(/\b([5-9]\d|100)\s*%/);
            if (pm) {
              payoutNum = parseInt(pm[1], 10);
              break;
            }
          }
          var expiryText = expiryEl ? ((expiryEl.value || expiryEl.textContent) || '').trim() : null;
          var expirySec = parseExpirySeconds(expiryText);

          if (pairText || payoutNum !== null || expirySec !== null) {
            safePost({
              kind: 'domTelemetry',
              pair: pairText,
              payoutPercent: payoutNum,
              expirySeconds: expirySec
            });
          }
        } catch (_) {}
      }

      function scheduleDomScrape() {
        var now = Date.now();
        if (now - lastDomEmit >= 750) {
          lastDomEmit = now;
          scrapeDomTelemetry();
        } else if (!domTimer) {
          domTimer = setTimeout(function() {
            domTimer = null;
            lastDomEmit = Date.now();
            scrapeDomTelemetry();
          }, 750);
        }
      }

      function installDomObserver() {
        try {
          if (!document.body || typeof MutationObserver === 'undefined') return;
          var observer = new MutationObserver(scheduleDomScrape);
          observer.observe(document.body, { childList: true, subtree: true, characterData: true });
          scheduleDomScrape();
        } catch (_) {}
      }

      if (document.readyState === 'loading') {
        document.addEventListener('DOMContentLoaded', installDomObserver, { once: true });
      } else {
        installDomObserver();
      }
    })();
    """#
}
