#!/usr/bin/env python3
"""分析 --ocr-test 报告：把视频画面里识别出的歌词与歌词库时间轴比对，判断是否同步。"""
import json
import re
import sys


def norm(s):
    return re.sub(r"[^\w]", "", s).lower()


def bigrams(s):
    return {s[i:i + 2] for i in range(len(s) - 1)}


def dice(a, b):
    if not a or not b:
        return 0.0
    return 2 * len(a & b) / (len(a) + len(b))


def main(path):
    r = json.load(open(path))
    timeline = [(x["start"], x["text"]) for x in r.get("lrcTimeline", []) if x["text"].strip()]
    samples = r.get("ocrSamples", [])
    print(f"歌词: {r.get('lyricTitle')} - {r.get('lyricArtist')} ({r.get('lyricSource')}), 时间轴行数 {len(timeline)}, OCR 样本 {len(samples)}")
    if not timeline or not samples:
        print("没有足够数据")
        return 2
    ok, bad = 0, 0
    for s in samples:
        t = s["videoTime"]
        ocr = s["ocr"]
        text = norm(" ".join(ocr))
        bg = bigrams(text)
        scored = sorted(((dice(bg, bigrams(norm(l))), st, l) for st, l in timeline), reverse=True)[:2]
        cur = max((i for i, (st, _) in enumerate(timeline) if st <= t), default=None)
        cur_line = timeline[cur] if cur is not None else None
        nxt = timeline[cur + 1] if cur is not None and cur + 1 < len(timeline) else None
        in_sync = False
        delta = None
        for sim, st, l in scored:
            if sim >= 0.3 and cur_line is not None and abs(st - cur_line[0]) < 0.01:
                in_sync = True
                delta = st - t
        # 若当前行文字没被识别出来，但下一行/上一行识别到了且相似度很高，也认为基本同步（滚动歌词一屏两行）
        if not in_sync:
            for sim, st, l in scored:
                if sim >= 0.5 and ((nxt and abs(st - nxt[0]) < 0.01) or (cur and abs(st - timeline[cur - 1][0]) < 0.01)):
                    in_sync = True
        ok += in_sync
        bad += not in_sync
        top = " / ".join(f"[{st:5.1f}] {l[:14]} ({sim:.2f})" for sim, st, l in scored)
        print(f"t={t:6.1f} {'OK ' if in_sync else 'BAD'} 当前行=[{cur_line[0] if cur_line else -1:5.1f}]{(cur_line[1] if cur_line else '')[:14]} | OCR: {' | '.join(ocr)[:60]} | 匹配: {top}")
    print(f"同步样本 {ok}/{len(samples)}")
    return 0 if bad <= max(1, len(samples) // 5) else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1]))
