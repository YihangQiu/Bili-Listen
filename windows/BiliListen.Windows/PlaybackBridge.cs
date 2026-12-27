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

          const knownSubtitleSelectors = [
            '.bpx-player-subtitle-panel-text',
            '.bpx-player-subtitle-text',
            '.bpx-player-subtitle-item-text',
            '.bpx-player-subtitle-current',
            '.bilibili-player-video-subtitle',
            "[class*='subtitle-position']",
            "[class*='subtitle-item']",
            "[class*='subtitle'][class*='text']",
            "[class*='subtitle'][class*='content']"
          ];

          function getSubtitle(video) {
            const player = video?.closest('.bpx-player-container, .bilibili-player') || document;
            const videoRect = video?.getBoundingClientRect();
            const selectors = [...knownSubtitleSelectors, '.bpx-player-subtitle-wrap'];
            const elements = [];

            for (const selector of selectors) {
              elements.push(...player.querySelectorAll(selector));
            }

            if (!elements.length && video) {
              elements.push(...player.querySelectorAll(
                "[class*='subtitle'], [class*='caption'], [data-testid*='subtitle'], [data-testid*='caption']"
              ));
            }

            for (const element of elements) {
              if (element.closest(
                '.bpx-player-control-bottom, .bpx-player-contextmenu, [class*="subtitle-setting"], [class*="subtitle-settings"]'
              )) continue;

              const style = getComputedStyle(element);
              const rect = element.getBoundingClientRect();
              if (style.display === 'none' || style.visibility === 'hidden' ||
                  Number(style.opacity || 1) <= 0 || rect.width <= 0 || rect.height <= 0)
                continue;

              if (videoRect && (rect.bottom < videoRect.top + videoRect.height * 0.4 ||
                  rect.top > videoRect.bottom || rect.right < videoRect.left || rect.left > videoRect.right))
                continue;

              const text = (element.innerText || element.textContent || '')
                .replace(/\s+/g, ' ')
                .trim();
              if (text.length > 0 && text.length <= 240 && /[\p{L}\p{N}]/u.test(text))
                return text;
            }

            return '';
          }

          let previous = '';
          let userMuted = false;
          let currentUrl = location.href;

          window.__biliListenToggleMute = function () {
            const video = getVideo();
            if (!video) return null;
            video.muted = !video.muted;
            userMuted = video.muted;
            return video.muted;
          };

          function sendState() {
            if (location.href !== currentUrl) {
              currentUrl = location.href;
              userMuted = false;
            }

            const video = getVideo();
            if (video && !userMuted) {
              video.muted = false;
              if (video.volume === 0) video.volume = 0.5;
            }
            const state = {
              url: location.href,
              title: document.title || 'B站',
              subtitle: getSubtitle(video),
              noVideo: !video,
              time: video?.currentTime || 0,
              duration: Number.isFinite(video?.duration) ? video.duration : 0,
              paused: video?.paused ?? true,
              muted: video?.muted ?? true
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
