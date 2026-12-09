import AppKit

// 命令行模式（--selftest 自测、--xxx 调试命令）不启动界面。
// 注意一：必须先同步判断是不是命令行模式，是才去 await。启动界面之前哪怕 await 一个立刻返回的函数，
//        主线程后面的派发任务也会停止投递，网页的加载回调就再也收不到。
// 注意二：这里的命令行入口必须直接 await，不能用"Task + semaphore.wait()"——那会堵住主线程，
//        而任务恰好要排在主线程上，永远死锁。
let arguments = CommandLine.arguments
if ToolCommands.isRequested(arguments) { exit(await ToolCommands.run(arguments) ?? 0) }

let application = NSApplication.shared
let delegate = AppDelegate(arguments: arguments)
application.delegate = delegate
application.setActivationPolicy(.regular)
application.run()
