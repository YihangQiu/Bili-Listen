// 列出某个进程显示在屏幕上的窗口位置和层级（不需要"屏幕录制"权限：只有位置，没有内容）。
// 界面测试时用它确认歌词面板、对话框是否真的出现在屏幕上：
//   swiftc -O tools/list_windows.swift -o /tmp/list_windows && /tmp/list_windows <进程号>
// 传 0 则列出所有程序在普通层级之上的窗口（菜单栏、悬浮面板、全屏应用）。
import CoreGraphics
import Foundation

let pid = Int32(CommandLine.arguments.dropFirst().first ?? "") ?? -1
let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
for w in list where pid <= 0 || (w[kCGWindowOwnerPID as String] as? Int) == Int(pid) {
    let b = w[kCGWindowBounds as String] as? [String: Any] ?? [:]
    let rect = "x=\(b["X"] ?? 0) y=\(b["Y"] ?? 0) w=\(b["Width"] ?? 0) h=\(b["Height"] ?? 0)"
    print("win=\(w[kCGWindowNumber as String] ?? 0) layer=\(w[kCGWindowLayer as String] ?? -1) \(rect) owner=\(w[kCGWindowOwnerName as String] ?? "")")
}
