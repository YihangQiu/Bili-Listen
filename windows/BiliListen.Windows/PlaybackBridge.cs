namespace BiliListen.Windows;

internal static class PlaybackBridge
{
    public const string Source = """
        (() => {
          if (window.__biliListenBridgeInstalled) return;
          window.__biliListenBridgeInstalled = true;

          function getVideo() {
            const preferred = document.querySelector(
              '.bpx-player-container video, #bilibili-player video, .bilibili-player-area video'
            );
            if (preferred) return preferred;

            const videos = Array.from(document.querySelectorAll('video'));
            return videos.sort((a, b) =>
              Number(b.paused === false) - Number(a.paused === false) ||
              (b.getBoundingClientRect().width * b.getBoundingClientRect().height) -
                (a.getBoundingClientRect().width * a.getBoundingClientRect().height)
            )[0] || null;
          }

          function getSubtitle() {
            const nodes = document.querySelectorAll(
              '.bpx-player-subtitle-panel-text, .bilibili-player-video-subtitle'
            );
            return Array.from(nodes)
              .map(node => (node.innerText || node.textContent || '').trim())
              .filter(Boolean)
              .join('\n');
          }

          let previous = '';
          function sendState() {
            const video = getVideo();
            const state = {
              title: document.title || 'B站',
              subtitle: getSubtitle(),
              noVideo: !video,
              time: video?.currentTime || 0,
              duration: Number.isFinite(video?.duration) ? video.duration : 0,
              paused: video?.paused ?? true
            };
            const serialized = JSON.stringify(state);
            if (serialized !== previous) {
              previous = serialized;
              window.chrome.webview.postMessage(state);
            }
          }

          setInterval(() => {
            try { sendState(); } catch (_) {}
          }, 250);
          document.addEventListener('play', sendState, true);
          document.addEventListener('pause', sendState, true);
          document.addEventListener('seeked', sendState, true);
          sendState();
        })();
        """;
}
