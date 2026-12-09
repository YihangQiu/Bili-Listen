import AppKit
import Vision

// 对测试截取的视频帧：找出绿色高亮的歌词行并识别文字。用法：green_ocr <目录> <输出json>
let dir = CommandLine.arguments[1]
let out = CommandLine.arguments[2]
let files = (try? FileManager.default.contentsOfDirectory(atPath: dir))?.filter { $0.hasSuffix(".jpg") }.sorted() ?? []
var results: [[String: Any]] = []
for f in files {
    guard let img = NSImage(contentsOfFile: dir + "/" + f), let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { continue }
    let w = cg.width, h = cg.height
    guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { continue }
    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
    guard let px = ctx.data else { continue }
    let p = px.bindMemory(to: UInt8.self, capacity: w * h * 4)
    // 每行绿色像素数（只看右侧 45%~ 区域，底部 12% 是进度条不计）
    var rows = [Int](repeating: 0, count: h)
    for y in Int(Double(h) * 0.12)..<Int(Double(h) * 0.90) {
        var c = 0
        for x in Int(Double(w) * 0.45)..<w {
            let i = (y * w + x) * 4
            let r = Int(p[i]), g = Int(p[i + 1]), b = Int(p[i + 2])
            if g > 150 && g > r + 50 && g > b + 40 { c += 1 }
        }
        rows[y] = c
    }
    // 找绿色像素最多的连续行带
    var best: (Int, Int, Int) = (0, 0, 0)
    var start = -1, sum = 0
    for y in 0..<h {
        if rows[y] > 3 {
            if start < 0 { start = y }
            sum += rows[y]
        } else if start >= 0 {
            if sum > best.2 { best = (start, y, sum) }
            start = -1; sum = 0
        }
    }
    var text = ""
    if best.2 > 40 {
        let y0 = max(0, best.0 - 8), y1 = min(h, best.1 + 8)
        let x0 = Int(Double(w) * 0.40)
        if let crop = cg.cropping(to: CGRect(x: x0, y: y0, width: w - x0, height: y1 - y0)) {
            let req = VNRecognizeTextRequest()
            req.recognitionLevel = .accurate
            req.recognitionLanguages = ["zh-Hans", "en-US"]
            let handler = VNImageRequestHandler(cgImage: crop, options: [:])
            try? handler.perform([req])
            text = (req.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
        }
    }
    let t = Double(f.replacingOccurrences(of: "frame_", with: "").replacingOccurrences(of: ".jpg", with: "")) ?? 0
    results.append(["time": t, "sung": text, "greenPixels": best.2, "band": [best.0, best.1]])
}
let data = try! JSONSerialization.data(withJSONObject: results, options: [.prettyPrinted, .sortedKeys])
try! data.write(to: URL(fileURLWithPath: out))
for r in results { print(String(format: "t=%6.1f green=%4d band=%@  %@", (r["time"] as! Double), r["greenPixels"] as! Int, "\(r["band"]!)", (r["sung"] as! String))) }
