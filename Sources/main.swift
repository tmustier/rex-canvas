import Foundation

let usage = """
rex-canvas: open a web page in a canvas beside a Rex pane.

  rex-canvas open URL [--id ID] [--beside BLOCK] [--session SESSION] [--split right|left|below|above] [--ratio PERCENT] [--float]
  rex-canvas navigate URL [--id ID]
  rex-canvas list [--all]             canvases beside this pane, or every canvas
  rex-canvas focus|reload|close [--id ID]
  rex-canvas context [--id ID]       what the person is looking at: page, selection, last click, page-provided context
  rex-canvas ask QUESTION [--id ID]  send a question with the page context to the agent pane, as the Ask agent field does
  rex-canvas eval JS [--id ID]
  rex-canvas screenshot PATH [--id ID]
  rex-canvas quit

open puts the page beside BLOCK (default $REX_BLOCK). It splits BLOCK when that gives the page the most room, as when
BLOCK is alone in its tab. Otherwise it opens a floating pane over the panes on BLOCK's roomiest side.
--split always splits (--ratio is the page's share, default 50); --float always floats. URL may be a URL, host:port or a file path.
Inside a canvas: cmd+shift+A (or the Ask agent button) sends a question with the selection to the agent pane;
cmd+option+arrow returns to Rex, cmd+W closes, cmd+R reloads, cmd+[ and cmd+] go back and forward.
"""

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("rex-canvas: \(message)\n".utf8))
    exit(1)
}

func printJSON(_ value: Any) {
    let data = try! JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys])
    print(String(decoding: data, as: UTF8.self))
}

struct Arguments {
    static let flags: Set<String> = ["all", "float"]
    var positional: [String] = []
    var options: [String: String] = [:]

    init(_ raw: ArraySlice<String>) {
        var iterator = raw.makeIterator()
        while let item = iterator.next() {
            if item.hasPrefix("--") {
                let name = String(item.dropFirst(2))
                if Arguments.flags.contains(name) {
                    options[name] = "true"
                } else if let equals = name.firstIndex(of: "=") {
                    options[String(name[..<equals])] = String(name[name.index(after: equals)...])
                } else {
                    guard let value = iterator.next() else { fail("--\(name) needs a value") }
                    options[name] = value
                }
            } else {
                positional.append(item)
            }
        }
    }
}

/// Every request names the calling pane, so commands without --id act on the canvas beside it.
func scoped(_ body: JSON) -> JSON {
    var body = body
    if let block = ProcessInfo.processInfo.environment["REX_BLOCK"] { body["from_block"] = block }
    return body
}

func request(_ body: JSON) -> JSON {
    guard let reply = ipcRequest(scoped(body)) else { fail("helper is not running") }
    if reply["ok"] as? Bool != true { fail(reply["error"] as? String ?? "request failed") }
    return reply
}

func normalise(_ target: String) -> String {
    if target.contains("://") { return target }
    let expanded = (target as NSString).expandingTildeInPath
    if FileManager.default.fileExists(atPath: expanded) {
        return URL(fileURLWithPath: expanded).standardizedFileURL.absoluteString
    }
    if target.hasPrefix("localhost") || target.hasPrefix("127.0.0.1") { return "http://\(target)" }
    return "https://\(target)"
}

func defaultID(for url: String, taken: Set<String>) -> String {
    let parsed = URL(string: url)
    var base = parsed?.deletingPathExtension().lastPathComponent ?? ""
    if base.isEmpty || base == "/" { base = parsed?.host ?? "canvas" }
    base = String(base.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }.prefix(24))
        .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    if base.isEmpty { base = "canvas" }
    var candidate = base
    var counter = 2
    while taken.contains(candidate) {
        candidate = "\(base)-\(counter)"
        counter += 1
    }
    return candidate
}

func jsonText(_ value: Any) -> String {
    String(decoding: try! JSONSerialization.data(withJSONObject: value), as: UTF8.self)
}

/// The window holding a pane, and the pane's rectangle as [x, y, w, h] fractions of that window, from Rex's session view.
func paneRect(session: String, block: String) -> (window: String, rect: [Double]) {
    let view = runRex(["api", "call", "-s", session, "session.view"])
    guard let json = (try? JSONSerialization.jsonObject(with: view)) as? JSON else { fail("rex session.view returned no JSON") }
    func find(_ node: JSON) -> [Double]? {
        if let id = node["block_id"] as? String { return id == block ? node["rect"] as? [Double] : nil }
        guard let split = node["split"] as? JSON else { return nil }
        return (split["before"] as? JSON).flatMap(find) ?? (split["after"] as? JSON).flatMap(find)
    }
    for window in json["windows"] as? [JSON] ?? [] {
        for layer in window["layers"] as? [JSON] ?? [] {
            if let layout = layer["layout"] as? JSON, let rect = find(layout), let id = window["window_id"] as? String {
                return (id, rect)
            }
        }
    }
    fail("pane \(block) is not in a window of session \(session); pass its full block ID")
}

/// The largest strip of the window beside a pane: full height to its left or right, or full width above or below it.
/// Ties go to the right, then left, below and above.
func roomiestStrip(beside rect: [Double]) -> [Double] {
    let (x, y, w, h) = (rect[0], rect[1], rect[2], rect[3])
    let strips = [[x + w, 0, 1 - x - w, 1], [0, 0, x, 1], [0, y + h, 1, 1 - y - h], [0, 0, 1, y]]
    return strips.max { $0[2] * $0[3] < $1[2] * $1[3] }!
}

/// Rounds a rectangle of window fractions inwards, so Rex's check that it fits inside the window holds.
func fitted(_ rect: [Double]) -> [Double] {
    let minX = (rect[0] * 10_000).rounded(.up) / 10_000, minY = (rect[1] * 10_000).rounded(.up) / 10_000
    let maxX = min(1, ((rect[0] + rect[2]) * 10_000).rounded(.down) / 10_000)
    let maxY = min(1, ((rect[1] + rect[3]) * 10_000).rounded(.down) / 10_000)
    return [minX, minY, maxX - minX, maxY - minY]
}

func runRex(_ arguments: [String]) -> Data {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["rex"] + arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    do { try process.run() } catch { fail("could not run rex: \(error)") }
    let output = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    if process.terminationStatus != 0 { fail("rex \(arguments.prefix(2).joined(separator: " ")) failed") }
    return output
}

func openCanvas(_ args: Arguments) {
    guard let target = args.positional.first else { fail("open needs a URL") }
    let url = normalise(target)
    let environment = ProcessInfo.processInfo.environment
    guard let session = args.options["session"] ?? environment["REX_SESSION"] else { fail("pass --session or run inside Rex") }
    guard let anchor = args.options["beside"] ?? environment["REX_BLOCK"] else { fail("pass --beside or run inside Rex") }
    // The full block ID, which the session view and canvas scoping use, whatever form --beside took.
    let inspected = (try? JSONSerialization.jsonObject(with: runRex(["block", "inspect", "-s", session, anchor, "--json"]))) as? JSON
    guard let beside = (inspected?["block"] as? JSON)?["block_id"] as? String else { fail("rex found no block \(anchor)") }
    guard ensureHelper() else { fail("helper did not start; see \(Paths.log)") }

    let existing = request(["command": "list", "all": true])["canvases"] as? [JSON] ?? []
    let taken = Set(existing.compactMap { $0["id"] as? String })
    if let id = args.options["id"], let canvas = existing.first(where: { $0["id"] as? String == id }) {
        guard canvas["agent_block"] as? String == beside else { fail("canvas \(id) belongs to another pane; choose another --id") }
        printJSON(request(["command": "navigate", "id": id, "url": url])["canvas"]!)
        return
    }
    let id = args.options["id"] ?? defaultID(for: url, taken: taken)
    let stub = [selfPath, "stub", id, url, beside]
    guard let ratio = Double(args.options["ratio"] ?? "50"), ratio > 0, ratio < 100 else { fail("--ratio must be between 1 and 99") }
    if args.options["split"] != nil, args.options["float"] != nil { fail("pass --split or --float, not both") }

    // Split the pane when that gives the page more room than the roomiest strip beside it, measured by area.
    // A pane alone in its tab has no strip beside it, so it is split; in a busy tab the page floats over neighbours.
    var floatBounds: [Double]?
    var window = ""
    if args.options["split"] == nil {
        let pane = paneRect(session: session, block: beside)
        window = pane.window
        let strip = roomiestStrip(beside: pane.rect)
        let splitArea = pane.rect[2] * pane.rect[3] * ratio / 100
        if strip[2] * strip[3] > splitArea {
            floatBounds = strip
        } else if args.options["float"] != nil {
            // No room beside the pane: float over its right part, where a split would have put the page.
            let (x, y, w, h) = (pane.rect[0], pane.rect[1], pane.rect[2], pane.rect[3])
            floatBounds = [x + w * (1 - ratio / 100), y, w * ratio / 100, h]
        }
    }

    let created: Data
    if let floatBounds {
        let layer: JSON = [
            "window_id": window, "bounds": fitted(floatBounds), "focus": false,
            "layout": ["block": ["flavor": "com.superlogical.terminal.shell", "label": "canvas:\(id)", "options": ["command": stub]]],
        ]
        created = runRex(["api", "call", "-s", session, "session.new_layer", jsonText(layer)])
    } else {
        created = runRex([
            "split", "-s", session, "-b", beside, "--split=\(args.options["split"] ?? "right")",
            "--ratio", args.options["ratio"] ?? "50", "--label", "canvas:\(id)", "--focus=false", "--json", "--",
        ] + stub)
    }
    guard let result = (try? JSONSerialization.jsonObject(with: created)) as? JSON,
          let placeholder = (result["block_ids"] as? [String])?.first else { fail("rex returned no block") }
    let reply = request([
        "command": "ensure", "id": id, "url": url, "session": session, "placeholder": placeholder, "agent_block": beside,
    ])
    printJSON(reply["canvas"]!)
}

signal(SIGPIPE, SIG_IGN)
let raw = CommandLine.arguments
guard raw.count >= 2 else { print(usage); exit(0) }
let args = Arguments(raw.dropFirst(2))
let id = args.options["id"] ?? ""

switch raw[1] {
case "helper":
    runHelper()
case "stub":
    guard args.positional.count >= 3 else { fail("stub needs ID, URL and agent block") }
    runStub(id: args.positional[0], url: args.positional[1], agentBlock: args.positional[2])
case "open":
    openCanvas(args)
case "navigate":
    guard let target = args.positional.first else { fail("navigate needs a URL") }
    printJSON(request(["command": "navigate", "id": id, "url": normalise(target)])["canvas"]!)
case "list":
    guard let reply = ipcRequest(scoped(["command": "list", "all": args.options["all"] == "true"])) else { printJSON([] as [Any]); exit(0) }
    printJSON(reply["canvases"] ?? [])
case "focus", "reload", "close":
    _ = request(["command": raw[1], "id": id])
case "ask":
    guard let text = args.positional.first else { fail("ask needs a question") }
    print(request(["command": "ask", "id": id, "text": text])["result"] as! String)
case "context":
    printJSON(request(["command": "context", "id": id])["context"] ?? [:])
case "eval":
    guard let js = args.positional.first else { fail("eval needs JavaScript") }
    printJSON(["value": request(["command": "eval", "id": id, "js": js])["value"] ?? NSNull()])
case "screenshot":
    guard let path = args.positional.first else { fail("screenshot needs a path") }
    let absolute = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).path
    print(request(["command": "screenshot", "id": id, "path": absolute])["path"] as! String)
case "quit":
    if ipcRequest(["command": "quit"]) == nil { print("helper was not running") }
case "-h", "--help", "help":
    print(usage)
default:
    fail("unknown command \(raw[1])\n\n\(usage)")
}
