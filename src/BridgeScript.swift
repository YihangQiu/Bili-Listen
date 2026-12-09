import Foundation

/// 注入到 B 站页面里的脚本：定时把 <video> 的播放状态发给原生层，并提供播放控制接口。
enum BridgeScript {
    static let messageHandlerName = "biliState"

    static let source = """
    (function () {
      if (window.__biliLyricsBridgeInstalled) return;
      window.__biliLyricsBridgeInstalled = true;
      var handler = null;
      function post(obj) {
        try {
          if (!handler) {
            handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers['biliState'];
          }
          if (handler) handler.postMessage(obj);
        } catch (e) {}
      }
      function findVideo() {
        var v = document.querySelector('.bpx-player-container video, #bilibili-player video, .bilibili-player-area video');
        if (v) return v;
        var all = document.querySelectorAll('video');
        if (!all.length) return null;
        var best = null, bestScore = -1;
        for (var i = 0; i < all.length; i++) {
          var el = all[i];
          var r = el.getBoundingClientRect();
          var score = (el.paused ? 0 : 1e6) + r.width * r.height + (isFinite(el.duration) ? Math.min(el.duration, 1e4) : 0);
          if (score > bestScore) { bestScore = score; best = el; }
        }
        return best;
      }
      function activePart() {
        var sel = '.video-pod__item.is-active, .video-pod__item.active, .video-pod__item--active, ' +
                  '.list-box li.on, .multip-list-item.on, .video-episode-card__item--active, ' +
                  '.video-pod__item[aria-selected="true"], .multip-list-item[aria-selected="true"]';
        var el = document.querySelector(sel);
        if (!el || !el.parentElement) return null;
        var idx = Array.prototype.indexOf.call(el.parentElement.children, el);
        return idx >= 0 ? idx + 1 : null;
      }
      function snapshot() {
        var url = location.href.split('#')[0];
        var v = findVideo();
        if (!v) return { url: url, title: document.title, noVideo: true, sentAt: Date.now() };
        return {
          url: url,
          title: document.title,
          time: v.currentTime || 0,
          duration: isFinite(v.duration) ? v.duration : 0,
          paused: v.paused,
          rate: v.playbackRate,
          ended: v.ended,
          muted: v.muted,
          part: activePart(),
          sentAt: Date.now()
        };
      }
      var last = null, n = 0;
      function tick() {
        n++;
        try {
          var s = snapshot();
          if (!last) { post(s); last = s; return; }
          var changed = s.url !== last.url || s.title !== last.title || s.paused !== last.paused ||
                        s.ended !== last.ended || s.part !== last.part || s.noVideo !== last.noVideo ||
                        Math.abs((s.time || 0) - (last.time || 0)) > 0.01 ||
                        Math.abs((s.duration || 0) - (last.duration || 0)) > 0.5;
          if (changed || n % 8 === 0) { post(s); }
          last = s;
        } catch (e) {}
      }
      setInterval(tick, 250);
      ['play', 'pause', 'seeked', 'ended', 'ratechange', 'loadedmetadata'].forEach(function (ev) {
        document.addEventListener(ev, function () { tick(); }, true);
      });
      window.__biliLyricsBridge = {
        tick: tick,
        control: function (cmd) {
          var v = findVideo();
          if (!v) return 'novideo';
          try {
            if (cmd === 'play') v.play();
            else if (cmd === 'pause') v.pause();
            else if (cmd === 'toggle') { if (v.paused) v.play(); else v.pause(); }
            else if (cmd === 'next') { var b = document.querySelector('[class*="ctrl-btn-next"], .bpx-player-ctrl-btn-next'); if (b) b.click(); }
            else if (cmd === 'prev') { var p = document.querySelector('[class*="ctrl-btn-prev"], .bpx-player-ctrl-btn-prev'); if (p) p.click(); }
          } catch (e) { return String(e); }
          return 'ok';
        },
        seek: function (t) { var v = findVideo(); if (v) { try { v.currentTime = t; } catch (e) {} } },
        setVolume: function (vol, muted) {
          var v = findVideo();
          if (!v) return 'novideo';
          v.volume = Math.max(0, Math.min(1, vol));
          v.muted = !!muted;
          return 'ok';
        },
        autoplay: function (vol) {
          var v = findVideo();
          if (!v) return 'novideo';
          try {
            v.muted = false;
            if (typeof vol === 'number') v.volume = Math.max(0, Math.min(1, vol));
            var p = v.play();
            if (p && p.catch) p.catch(function () {});
          } catch (e) {}
          var btn = document.querySelector('.bpx-player-video-btn, .bilibili-player-video-btn, .bpx-player-ctrl-play, .bilibili-player-video-btn-start');
          if (btn && v.paused) btn.click();
          return v.paused ? 'still-paused' : 'playing';
        },
        snapshot: snapshot
      };
      if (document.readyState === 'loading') {
        document.addEventListener('DOMContentLoaded', function () { tick(); });
      }
      tick();
    })();
    """

    /// 把控制命令发给页面。
    static func control(_ cmd: String) -> String {
        "window.__biliLyricsBridge ? window.__biliLyricsBridge.control('\(cmd)') : 'nobridge'"
    }
}
