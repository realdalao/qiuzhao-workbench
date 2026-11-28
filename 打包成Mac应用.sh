#!/bin/bash
# 秋招工作台 · 打包成 Mac 应用（分享版）
# 用法：把本脚本、index.html、秋招工作台图标.b64 放在同一个文件夹里，
#       在终端运行：bash 打包成Mac应用.sh
# 需要 Xcode 命令行工具（脚本会引导安装）。产物：桌面上的「秋招工作台.app」。
# 数据保存在 ~/Library/Application Support/QiuzhaoWorkbench/data.json，
# 应用运行时会监视该文件：被外部改写后自动同步进页面。
DIR="$(cd "$(dirname "$0")" && pwd)"
LOG="$DIR/秋招工作台-打包日志.txt"
exec > >(tee "$LOG") 2>&1
echo "=== 秋招工作台打包开始 ==="
date

DESK="$HOME/Desktop"
SRC="$DIR/index.html"
APP="$DESK/秋招工作台.app"
DATAFILE="$HOME/Library/Application Support/QiuzhaoWorkbench/data.json"

# index.html 不在时，从现有 app 包里取回（包内有一份完整副本）
if [ ! -f "$SRC" ] && [ -f "$APP/Contents/Resources/index.html" ]; then
  echo "ℹ️ 数据目录里源文件不在，从 app 包内恢复一份"
  mkdir -p "$(dirname "$SRC")"
  cp "$APP/Contents/Resources/index.html" "$SRC"
fi
if [ ! -f "$SRC" ]; then
  echo "❌ 找不到源文件：$SRC"
  echo "按任意键关闭本窗口"; read -n 1; exit 1
fi
echo "✅ 源文件已找到（$(stat -f%z "$SRC") 字节）"
if [ -f "$DATAFILE" ]; then
  echo "✅ 已有数据文件将保留并继续使用：$DATAFILE"
fi

if ! swiftc --version >/dev/null 2>&1; then
  echo "⚠️ 还没有安装苹果命令行开发工具，正在调起安装窗口……"
  echo "请在弹出的窗口里点「安装」，装完之后，重新运行本脚本（还是同一行命令）。"
  xcode-select --install
  echo "按任意键关闭本窗口"; read -n 1; exit 1
fi
echo "✅ 编译工具可用：$(swiftc --version | head -n 1)"

BUILD="$(mktemp -d)"
echo "构建目录：$BUILD"

cat > "$BUILD/main.swift" <<'SWIFT'
import Cocoa
import WebKit

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate, WKScriptMessageHandler {
    var window: NSWindow!
    var webView: WKWebView!
    var lastSynced: String = ""
    var didSeedReload = false
    var syncTimer: Timer?
    var activityToken: NSObjectProtocol?
    var fileWatcher: DispatchSourceFileSystemObject?

    // 实时数据文件：AI 直接维护的就是这个 JSON
    let dataFileURL: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = base.appendingPathComponent("QiuzhaoWorkbench", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("data.json")
    }()

    func writeDataFile(_ s: String) {
        try? s.write(to: dataFileURL, atomically: true, encoding: .utf8)
    }

    func readDataFile() -> String {
        return (try? String(contentsOf: dataFileURL, encoding: .utf8)) ?? ""
    }

    func savedAt(of json: String) -> String {
        guard !json.isEmpty,
              let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let s = obj["savedAt"] as? String else { return "" }
        return s
    }

    // savedAt 按真实时间解析（兼容 Z 与 +08:00 等偏移格式）；解析不了才退回字符串比较。
    // 2026-11-22 v7 修复：此前全程字符串比较，偏移格式时间戳会假性「更新」、回滚用户操作。
    func parseSavedDate(_ s: String) -> Date? {
        if s.isEmpty { return nil }
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: s) { return d }
        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime]
        return f2.date(from: s)
    }
    func savedNewer(_ a: String, than b: String) -> Bool {
        if a == b { return false }
        if let da = parseSavedDate(a), let db = parseSavedDate(b) { return da > db }
        return a > b
    }
    func savedSameVersion(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        if let da = parseSavedDate(a), let db = parseSavedDate(b) { return da == db }
        return false
    }

    // 把文件里的数据推回页面（页面本地存储 + 刷新显示）
    func pushToPage(_ json: String, alert: Bool) {
        guard let data = try? JSONSerialization.data(withJSONObject: [json], options: []),
              let arrStr = String(data: data, encoding: .utf8) else { return }
        let js = "localStorage.setItem('qz-single-db-v1', \(arrStr)[0]); location.reload();"
        lastSynced = json
        webView.evaluateJavaScript(js) { _, _ in }
        if alert {
            let a = NSAlert()
            a.messageText = "数据刚刚被外部更新"
            a.informativeText = "你刚才的修改是基于旧版本做的，已自动刷新到最新数据，请重新操作一次。"
            a.addButton(withTitle: "好")
            a.runModal()
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "qzsave", let s = message.body as? String, !s.isEmpty else { return }
        // 消息格式：{"prevSaved": "页面基于的版本号", "value": "新数据全文"}
        if let data = s.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let value = obj["value"] as? String {
            let prevSaved = obj["prevSaved"] as? String ?? ""
            let fileStr = readDataFile()
            if value == fileStr {
                lastSynced = value
                return
            }
            let fileSaved = savedAt(of: fileStr)
            if fileStr.isEmpty || fileSaved.isEmpty || savedSameVersion(fileSaved, prevSaved) {
                // 正常顺延保存：文件没被别人动过
                lastSynced = value
                writeDataFile(value)
            } else {
                // 文件已被外部（AI）更新，页面这次保存基于旧版本 → 拒绝并推回最新数据
                pushToPage(fileStr, alert: true)
            }
        } else {
            // 旧格式兜底
            lastSynced = s
            writeDataFile(s)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 退出 App Nap 节流：让定时器与 JS 评估在应用处于后台时也保持运行
        activityToken = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "秋招工作台数据同步")

        let fileJSON = readDataFile()
        let jsonLiteral = fileJSON.isEmpty ? "null" : fileJSON
        // 启动脚本只负责把文件数据挂到 window 上；真正读写 localStorage 的动作推迟到页面加载完成后（见 installBridge），
        // 因为页面启动瞬间访问 localStorage 会被引擎拦截。
        let shim = "window.__QZ_FILE_JSON__ = \(jsonLiteral);"

        let config = WKWebViewConfiguration()
        config.websiteDataStore = WKWebsiteDataStore.default()
        let ucc = WKUserContentController()
        ucc.add(self, name: "qzsave")
        ucc.addUserScript(WKUserScript(source: shim, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        config.userContentController = ucc

        let frame = NSRect(x: 0, y: 0, width: 1280, height: 860)
        webView = WKWebView(frame: frame, configuration: config)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsMagnification = true

        window = NSWindow(contentRect: frame,
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "秋招工作台"
        window.minSize = NSSize(width: 900, height: 600)
        window.delegate = self
        window.contentView = webView
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        startWatching()
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            self.syncTick()
        }

        // 页面文件优先读数据目录里的 index.html（助手可直接更新、无需重新打包）；不存在时从包内种子拷贝一份
        let extIndex = dataFileURL.deletingLastPathComponent().appendingPathComponent("index.html")
        if !FileManager.default.fileExists(atPath: extIndex.path), let bundled = Bundle.main.url(forResource: "index", withExtension: "html") {
            try? FileManager.default.copyItem(at: bundled, to: extIndex)
        }
        if FileManager.default.fileExists(atPath: extIndex.path) {
            webView.loadFileURL(extIndex, allowingReadAccessTo: extIndex.deletingLastPathComponent())
        } else if let bundled = Bundle.main.url(forResource: "index", withExtension: "html") {
            webView.loadFileURL(bundled, allowingReadAccessTo: bundled.deletingLastPathComponent())
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { return false }

    // v7：点左上角红色关闭按钮只隐藏窗口、不退出应用，应用留在程序坞继续运行（数据同步不断）。
    // 真正退出走菜单或 Cmd+Q。
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        return false
    }

    // 点程序坞图标（或从启动台再次打开）时，把隐藏的窗口重新显示出来
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        return true
    }

    // 监视数据文件：被外部改写后立刻同步（原子替换导致描述符失效时自动重挂）
    func startWatching() {
        let fd = open(dataFileURL.path, O_EVTONLY)
        if fd < 0 { return }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend, .attrib, .rename, .delete], queue: .main)
        src.setEventHandler {
            let events = src.data
            if events.contains(.delete) || events.contains(.rename) {
                self.fileWatcher?.cancel()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    self.startWatching()
                    self.syncTick()
                }
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    self.syncTick()
                }
            }
        }
        src.setCancelHandler { close(fd) }
        src.resume()
        fileWatcher = src
    }

    // 页面加载完成后注入桥接：1) 若数据文件更新，把文件数据推入页面存储并刷新一次；2) 给 localStorage 装上带版本校验的保存钩子
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        installBridge()
        startSyncTimer()
    }

    func installBridge() {
        let js = """
        (function () {
          var KEY = 'qz-single-db-v1';
          try {
            if (!window.__QZ_HOOKED__) {
              window.__QZ_HOOKED__ = true;
              var orig = localStorage.setItem.bind(localStorage);
              localStorage.setItem = function (k, v) {
                var prev = null;
                try { prev = localStorage.getItem(k); } catch (e) {}
                orig(k, v);
                if (k === KEY && window.webkit && webkit.messageHandlers && webkit.messageHandlers.qzsave) {
                  var prevSaved = '';
                  try { prevSaved = prev ? (JSON.parse(prev).savedAt || '') : ''; } catch (e) {}
                  webkit.messageHandlers.qzsave.postMessage(JSON.stringify({ prevSaved: prevSaved, value: v }));
                }
              };
            }
          } catch (e) {}
          try {
            var f = window.__QZ_FILE_JSON__;
            if (f) {
              var cur = null;
              try { cur = JSON.parse(localStorage.getItem(KEY) || 'null'); } catch (e) {}
              var curSaved = cur ? (cur.savedAt || '') : '';
              var fT = Date.parse(f.savedAt || ''), cT = Date.parse(curSaved || '');
              var fNewer = isNaN(fT) ? ((f.savedAt || '') > curSaved) : (isNaN(cT) || fT > cT);
              if (fNewer) {
                localStorage.setItem(KEY, JSON.stringify(f));
                return 'seeded';
              }
            }
          } catch (e) {}
          return 'ok';
        })()
        """
        webView.evaluateJavaScript(js) { result, _ in
            if let r = result as? String, r == "seeded", !self.didSeedReload {
                self.didSeedReload = true
                self.webView.reload()
            }
        }
    }

    // 双向心跳：每 10 秒仲裁一次页面与文件，按 savedAt 新者胜
    func startSyncTimer() {
        if syncTimer != nil { return }
        syncTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { _ in
            self.syncTick()
        }
    }

    func syncTick() {
        guard let wv = webView else { return }
        wv.evaluateJavaScript("localStorage.getItem('qz-single-db-v1')") { result, _ in
            let page = result as? String ?? ""
            let file = self.readDataFile()
            if page.isEmpty && file.isEmpty { return }
            if page == file { self.lastSynced = page; return }
            if file.isEmpty {
                self.lastSynced = page
                self.writeDataFile(page)
                return
            }
            if page.isEmpty {
                self.pushToPage(file, alert: false)
                return
            }
            let pSaved = self.savedAt(of: page)
            let fSaved = self.savedAt(of: file)
            if !self.savedNewer(pSaved, than: fSaved) {
                // 文件较新（AI 刚改过）→ 推入页面刷新
                self.pushToPage(file, alert: false)
            } else {
                // 页面较新（钩子漏掉的保存）→ 抄回文件
                self.lastSynced = page
                self.writeDataFile(page)
            }
        }
    }

    // 外链（网申入口等 http/https 链接）交给默认浏览器打开
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if navigationAction.shouldPerformDownload {
            decisionHandler(.download)
            return
        }
        if let url = navigationAction.request.url,
           navigationAction.navigationType == .linkActivated,
           let scheme = url.scheme, scheme == "http" || scheme == "https" {
            NSWorkspace.shared.open(url)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    // 导出数据等下载动作：存到「下载」文件夹
    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!
        var dest = downloads.appendingPathComponent(suggestedFilename)
        var counter = 1
        while FileManager.default.fileExists(atPath: dest.path) {
            let name = (suggestedFilename as NSString).deletingPathExtension
            let ext = (suggestedFilename as NSString).pathExtension
            dest = downloads.appendingPathComponent(ext.isEmpty ? "\(name)-\(counter)" : "\(name)-\(counter).\(ext)")
            counter += 1
        }
        completionHandler(dest)
    }

    // target=_blank 的链接也在默认浏览器打开
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url, let scheme = url.scheme, scheme == "http" || scheme == "https" {
            NSWorkspace.shared.open(url)
        }
        return nil
    }

    // 网页里的弹窗（alert / confirm / prompt）
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "好")
        alert.runModal()
        completionHandler()
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "确定")
        alert.addButton(withTitle: "取消")
        completionHandler(alert.runModal() == .alertFirstButtonReturn)
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        let alert = NSAlert()
        alert.messageText = prompt
        alert.addButton(withTitle: "确定")
        alert.addButton(withTitle: "取消")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = defaultText ?? ""
        alert.accessoryView = field
        let ok = alert.runModal() == .alertFirstButtonReturn
        completionHandler(ok ? field.stringValue : nil)
    }

    // 导入数据时的文件选择框
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        completionHandler(panel.runModal() == .OK ? panel.urls : nil)
    }
}

func buildMenus() {
    let mainMenu = NSMenu()
    let appMenuItem = NSMenuItem()
    mainMenu.addItem(appMenuItem)
    let appMenu = NSMenu()
    appMenu.addItem(withTitle: "退出秋招工作台", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    appMenuItem.submenu = appMenu

    let editMenuItem = NSMenuItem()
    mainMenu.addItem(editMenuItem)
    let editMenu = NSMenu(title: "编辑")
    editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
    let redo = editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
    redo.keyEquivalentModifierMask = [.command, .shift]
    editMenu.addItem(NSMenuItem.separator())
    editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    editMenu.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    editMenuItem.submenu = editMenu
    NSApp.mainMenu = mainMenu
}

let delegate = AppDelegate()
NSApplication.shared.delegate = delegate
buildMenus()
NSApplication.shared.run()
SWIFT

echo "正在编译……"
if ! swiftc -O "$BUILD/main.swift" -o "$BUILD/QiuzhaoWorkbench"; then
  echo "❌ 编译失败，详情见本日志上方报错。"
  echo "按任意键关闭本窗口"; read -n 1; exit 1
fi
echo "✅ 编译完成"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BUILD/QiuzhaoWorkbench" "$APP/Contents/MacOS/QiuzhaoWorkbench"
cp "$SRC" "$APP/Contents/Resources/index.html"
if [ -f "$DIR/秋招工作台图标.icns" ]; then
  cp "$DIR/秋招工作台图标.icns" "$APP/Contents/Resources/AppIcon.icns"
elif [ -f "$DIR/秋招工作台图标.b64" ]; then
  # 仓库里图标以 base64 文本存放（Git 不便传二进制），打包时解码回来
  base64 -D -i "$DIR/秋招工作台图标.b64" -o "$APP/Contents/Resources/AppIcon.icns" 2>/dev/null \
    || base64 --decode "$DIR/秋招工作台图标.b64" > "$APP/Contents/Resources/AppIcon.icns"
fi

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>秋招工作台</string>
  <key>CFBundleDisplayName</key><string>秋招工作台</string>
  <key>CFBundleIdentifier</key><string>com.qiuzhao.workbench</string>
  <key>CFBundleVersion</key><string>7</string>
  <key>CFBundleShortVersionString</key><string>7.0</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleExecutable</key><string>QiuzhaoWorkbench</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>11.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

codesign --force --deep --sign - "$APP" 2>/dev/null || echo "（签名步骤跳过，本机自用不影响打开）"
xattr -dr com.apple.quarantine "$APP" 2>/dev/null || true
# 把页面同步到数据目录：应用优先读数据目录里的 index.html，之后想换页面只改这一份、重开应用即生效
mkdir -p "$(dirname "$DATAFILE")"
cp "$SRC" "$(dirname "$DATAFILE")/index.html"
rm -rf "$BUILD"

echo ""
echo "🎉 打包完成：$APP"
echo "数据文件：$DATAFILE"
echo "正在打开应用……"
open "$APP"
echo "按任意键关闭本窗口"
read -n 1
