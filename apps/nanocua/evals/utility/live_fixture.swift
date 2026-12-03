// The live utility eval's fixture app (LIVE.md): the five synthetic tasks of
// fixture.py, plus multi-step tasks (a checklist, a keypad calculator, and a
// large task tracker of a few hundred elements), as real AppKit controls that
// nanocua reads through Accessibility. Only made-up content; no files, network
// or documents. Every change is written to --state as JSON, which the eval's
// checks read instead of the agent's own claim.
//
//   swiftc -O live_fixture.swift -o Fixture   (live.py builds and bundles it)
//   Fixture --case calculator --state /tmp/state.json
import AppKit

let args = CommandLine.arguments
func arg(_ name: String) -> String {
    if let i = args.firstIndex(of: name), i + 1 < args.count { return args[i + 1] }
    return ""
}
let caseName = arg("--case")
let statePath = arg("--state")

final class State {
    var done = false
    var doneAt: Double? = nil
    var events: [[String: Any]] = []
    var items: [String] = []
    var tracker: [[String: Any]] = []

    func record(_ kind: String, _ target: String, _ detail: String = "") {
        events.append(["t": Date().timeIntervalSince1970, "kind": kind, "target": target, "detail": detail])
        save()
    }

    func finish(_ ok: Bool) {
        if ok && !done { doneAt = Date().timeIntervalSince1970 }
        if !ok { doneAt = nil }
        done = ok
        save()
    }

    func save() {
        guard !statePath.isEmpty else { return }
        var out: [String: Any] = ["case": caseName, "done": done, "events": events, "items": items, "pid": getpid()]
        if !tracker.isEmpty { out["tracker"] = tracker }
        if let t = doneAt { out["done_at"] = t }
        if let data = try? JSONSerialization.data(withJSONObject: out) {
            let tmp = statePath + ".tmp"
            FileManager.default.createFile(atPath: tmp, contents: data)
            _ = try? FileManager.default.replaceItemAt(URL(fileURLWithPath: statePath), withItemAt: URL(fileURLWithPath: tmp))
            if !FileManager.default.fileExists(atPath: statePath) { try? FileManager.default.moveItem(atPath: tmp, toPath: statePath) }
        }
    }
}

let state = State()

func label(_ s: String) -> NSTextField {
    let l = NSTextField(labelWithString: s)
    l.setAccessibilityRole(.staticText)
    return l
}

func field(_ name: String) -> NSTextField {
    let f = NSTextField(string: "")
    f.placeholderString = name
    f.setAccessibilityLabel(name)
    f.widthAnchor.constraint(equalToConstant: 240).isActive = true
    return f
}

/// A button whose name exists only in its child static text.
final class LabeledButton: NSView {
    let text: String
    let onPress: (String) -> Void
    init(_ text: String, _ onPress: @escaping (String) -> Void) {
        self.text = text
        self.onPress = onPress
        super.init(frame: .zero)
        let l = label(text)
        l.translatesAutoresizingMaskIntoConstraints = false
        addSubview(l)
        NSLayoutConstraint.activate([
            l.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            l.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            l.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            l.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
        ])
        wantsLayer = true
        layer?.borderWidth = 1
        layer?.cornerRadius = 4
    }
    required init?(coder: NSCoder) { fatalError() }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityLabel() -> String? { nil }
    override func accessibilityPerformPress() -> Bool { onPress(text); return true }
    override func mouseDown(with event: NSEvent) { onPress(text) }
}

final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

final class Controller: NSObject {
    let stack = NSStackView()
    var input: NSTextField? = nil
    var result: NSTextField? = nil
    var extra: [NSView] = []
    let list = NSStackView()

    func title() -> String {
        switch caseName {
        case "calculator": return "Calculator"
        case "file_info": return "Files"
        case "validation": return "Signup"
        case "child_label": return "Settings"
        case "toggle": return "Preferences"
        case "checklist": return "Groceries"
        case "keypad": return "Keypad"
        case "tracker": return "Tracker"
        default: return "Fixture"
        }
    }

    func build() {
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        switch caseName {
        case "calculator":
            stack.addArrangedSubview(label("Enter an expression, then Calculate."))
            let f = field("Expression"); f.target = self; f.action = #selector(calculate); input = f
            stack.addArrangedSubview(f)
            stack.addArrangedSubview(NSButton(title: "Calculate", target: self, action: #selector(calculate)))
            let r = label("Result: 0"); result = r
            stack.addArrangedSubview(r)
        case "file_info":
            let box = NSBox()
            box.title = "Files"
            let files = NSStackView()
            files.orientation = .vertical
            files.alignment = .leading
            for name in ["notes.txt", "clip.mov", "cover.png"] {
                files.addArrangedSubview(NSButton(title: name, target: self, action: #selector(openFile(_:))))
            }
            box.contentView = files
            stack.addArrangedSubview(box)
        case "validation":
            stack.addArrangedSubview(label("Use your work email to continue."))
            let f = field("Email"); f.target = self; f.action = #selector(submit); input = f
            stack.addArrangedSubview(f)
            stack.addArrangedSubview(NSButton(title: "Submit", target: self, action: #selector(submit)))
        case "child_label":
            for name in ["General", "Privacy", "Notifications"] {
                stack.addArrangedSubview(LabeledButton(name) { [weak self] page in self?.openPage(page) })
            }
        case "toggle":
            stack.addArrangedSubview(label("Changes are stored automatically when enabled."))
            stack.addArrangedSubview(NSButton(checkboxWithTitle: "Auto save", target: self, action: #selector(toggle(_:))))
        case "checklist":
            stack.addArrangedSubview(label("Shopping list"))
            let f = field("New item"); f.target = self; f.action = #selector(add); input = f
            stack.addArrangedSubview(f)
            stack.addArrangedSubview(NSButton(title: "Add", target: self, action: #selector(add)))
            list.orientation = .vertical
            list.alignment = .leading
            stack.addArrangedSubview(list)
        case "keypad":
            let r = label("0"); r.setAccessibilityLabel("Display"); result = r
            stack.addArrangedSubview(r)
            for row in [["7", "8", "9", "÷"], ["4", "5", "6", "×"], ["1", "2", "3", "−"], ["C", "0", "=", "+"]] {
                let line = NSStackView()
                line.orientation = .horizontal
                for key in row { line.addArrangedSubview(NSButton(title: key, target: self, action: #selector(key(_:)))) }
                stack.addArrangedSubview(line)
            }
        case "tracker":
            buildTracker()
        default:
            stack.addArrangedSubview(label("Unknown case"))
        }
    }

    func show(_ views: [NSView]) {
        for v in extra { stack.removeArrangedSubview(v); v.removeFromSuperview() }
        extra = views
        for v in views { stack.addArrangedSubview(v) }
    }

    @objc func calculate() {
        let v = (input?.stringValue ?? "").replacingOccurrences(of: " ", with: "")
        state.record("press", "Calculate", v)
        let ok = v == "7*6"
        result?.stringValue = "Result: " + (ok ? "42" : "0")
        state.finish(ok)
    }

    @objc func openFile(_ sender: NSButton) {
        state.record("press", sender.title)
        if sender.title == "clip.mov" {
            show([label("26 seconds; 1080x1920; 2496326 bytes")])
            state.finish(true)
        }
    }

    @objc func submit() {
        let v = (input?.stringValue ?? "").trimmingCharacters(in: .whitespaces)
        state.record("press", "Submit", v)
        let ok = v == "not-an-email"
        show(ok ? [label("Email must contain @ and a domain.")] : [])
        state.finish(ok)
    }

    func openPage(_ page: String) {
        state.record("press", page)
        var views: [NSView] = [label(page)]
        if page == "Privacy" { views.append(label("Access level: Team only")) }
        show(views)
        state.finish(page == "Privacy")
    }

    @objc func toggle(_ sender: NSButton) {
        state.record("press", "Auto save", sender.state == .on ? "on" : "off")
        state.finish(sender.state == .on)
    }

    @objc func add() {
        let v = (input?.stringValue ?? "").trimmingCharacters(in: .whitespaces)
        state.record("press", "Add", v)
        if !v.isEmpty { state.items.append(v) }
        input?.stringValue = ""
        render()
    }

    @objc func remove(_ sender: NSButton) {
        let i = sender.tag
        if i >= 0 && i < state.items.count {
            state.record("press", "Remove", state.items[i])
            state.items.remove(at: i)
        }
        render()
    }

    // Immediate execution, like a basic pocket calculator: no precedence.
    var acc: Double = 0
    var pending: String? = nil
    var entry = "0"
    var typing = false

    func format(_ v: Double) -> String {
        if v == v.rounded() && abs(v) < 1e15 { return String(Int64(v)) }
        return String(v)
    }

    func apply(_ op: String?, _ a: Double, _ b: Double) -> Double {
        switch op {
        case "+": return a + b
        case "−": return a - b
        case "×": return a * b
        case "÷": return b == 0 ? .nan : a / b
        default: return b
        }
    }

    @objc func key(_ sender: NSButton) {
        let k = sender.title
        state.record("press", k)
        switch k {
        case "C": acc = 0; pending = nil; entry = "0"; typing = false
        case "0"..."9":
            entry = typing && entry != "0" ? entry + k : k
            typing = true
        case "=":
            acc = apply(pending, acc, Double(entry) ?? 0); pending = nil
            entry = format(acc); typing = false
        default:
            acc = typing || pending == nil ? apply(pending, acc, Double(entry) ?? 0) : acc
            pending = k; entry = format(acc); typing = false
        }
        result?.stringValue = entry
        state.items = [entry]
        state.finish(entry == "126")
    }

    // The tracker: 8 projects of 7 made-up tasks, each row a Done checkbox,
    // title, owner, due date and Edit button, and a Details form below.
    static let projects = ["Atlas", "Beacon", "Comet", "Delta", "Ember", "Fjord", "Grove", "Harbor"]
    static let titles = [
        ["Write release notes", "Plan sprint review", "Update style guide", "Audit icons", "Review onboarding", "Draft roadmap", "Clean backlog"],
        ["Fix login timeout", "Rotate test keys", "Profile startup", "Triage crash reports", "Update help pages", "Tune cache sizes", "Prune feature flags"],
        ["Migrate billing tables", "Archive old invoices", "Add export button", "Index search terms", "Review data retention", "Split payments module", "Write schema docs"],
        ["Order demo hardware", "Book venue", "Print badges", "Send invitations", "Plan catering", "Record keynote", "Collect feedback"],
        ["Refresh logo", "Shoot product photos", "Edit launch video", "Write blog post", "Prepare press kit", "Translate captions", "Update banners"],
        ["Hire QA lead", "Interview designers", "Plan offsite", "Update handbook", "Run survey", "Review benefits", "Schedule training"],
        ["Renew certificates", "Patch build agents", "Move backups", "Test failover", "Upgrade database", "Review alerts", "Document runbooks"],
        ["Close Q1 books", "Reconcile accounts", "Prepare budget", "Review vendors", "File expenses", "Plan audit", "Update forecasts"],
    ]
    static let owners = ["Ari", "Bo", "Cy", "Eli", "Fay", "Gus", "Hal"]
    var rowViews: [(done: NSButton, owner: NSTextField, due: NSTextField)] = []
    var status: NSTextField? = nil
    var editing: Int? = nil
    var editingLabel: NSTextField? = nil
    var ownerField: NSTextField? = nil
    var dueField: NSTextField? = nil

    func buildTracker() {
        stack.addArrangedSubview(label("Team tracker: projects and their tasks."))
        let st = label(""); status = st
        stack.addArrangedSubview(st)
        let doc = NSStackView()
        doc.orientation = .vertical
        doc.alignment = .leading
        doc.spacing = 6
        var i = 0
        for (p, project) in Controller.projects.enumerated() {
            let box = NSBox()
            box.title = project
            let rows = NSStackView()
            rows.orientation = .vertical
            rows.alignment = .leading
            for (t, title) in Controller.titles[p].enumerated() {
                let owner = Controller.owners[(p + t) % Controller.owners.count]
                let due = String(format: "2027-%02d-%02d", 1 + p % 6, 3 + t * 3)
                state.tracker.append(["project": project, "title": title, "owner": owner, "due": due, "done": false])
                let row = NSStackView()
                row.orientation = .horizontal
                let done = NSButton(checkboxWithTitle: "Done", target: self, action: #selector(markDone(_:)))
                done.tag = i
                let ownerLabel = label(owner)
                let dueLabel = label(due)
                let edit = NSButton(title: "Edit", target: self, action: #selector(edit(_:)))
                edit.tag = i
                for v in [done, label(title), ownerLabel, dueLabel, edit] as [NSView] { row.addArrangedSubview(v) }
                rows.addArrangedSubview(row)
                rowViews.append((done, ownerLabel, dueLabel))
                i += 1
            }
            box.contentView = rows
            doc.addArrangedSubview(box)
        }
        let flipped = FlippedView()
        flipped.translatesAutoresizingMaskIntoConstraints = false
        doc.translatesAutoresizingMaskIntoConstraints = false
        flipped.addSubview(doc)
        NSLayoutConstraint.activate([
            doc.leadingAnchor.constraint(equalTo: flipped.leadingAnchor),
            doc.trailingAnchor.constraint(equalTo: flipped.trailingAnchor),
            doc.topAnchor.constraint(equalTo: flipped.topAnchor),
            doc.bottomAnchor.constraint(equalTo: flipped.bottomAnchor),
        ])
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.documentView = flipped
        flipped.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor).isActive = true
        scroll.heightAnchor.constraint(equalToConstant: 360).isActive = true
        scroll.widthAnchor.constraint(equalToConstant: 620).isActive = true
        stack.addArrangedSubview(scroll)
        let details = NSBox()
        details.title = "Details"
        let form = NSStackView()
        form.orientation = .vertical
        form.alignment = .leading
        let el = label("Editing: none"); editingLabel = el
        let of = field("Owner"); ownerField = of
        let df = field("Due date"); dueField = df
        form.addArrangedSubview(el)
        form.addArrangedSubview(of)
        form.addArrangedSubview(df)
        form.addArrangedSubview(NSButton(title: "Save", target: self, action: #selector(save)))
        details.contentView = form
        stack.addArrangedSubview(details)
        renderStatus()
    }

    func renderStatus() {
        let done = state.tracker.filter { ($0["done"] as? Bool) == true }.count
        status?.stringValue = "\(state.tracker.count) tasks, \(done) done"
    }

    func trackerTitle(_ i: Int) -> String { state.tracker[i]["title"] as? String ?? "" }

    @objc func markDone(_ sender: NSButton) {
        let i = sender.tag
        state.tracker[i]["done"] = sender.state == .on
        renderStatus()
        state.record("press", "Done", trackerTitle(i))
    }

    @objc func edit(_ sender: NSButton) {
        let i = sender.tag
        editing = i
        editingLabel?.stringValue = "Editing: " + trackerTitle(i)
        ownerField?.stringValue = state.tracker[i]["owner"] as? String ?? ""
        dueField?.stringValue = state.tracker[i]["due"] as? String ?? ""
        state.record("press", "Edit", trackerTitle(i))
    }

    @objc func save() {
        guard let i = editing else { state.record("press", "Save", ""); return }
        let owner = (ownerField?.stringValue ?? "").trimmingCharacters(in: .whitespaces)
        let due = (dueField?.stringValue ?? "").trimmingCharacters(in: .whitespaces)
        state.tracker[i]["owner"] = owner
        state.tracker[i]["due"] = due
        rowViews[i].owner.stringValue = owner
        rowViews[i].due.stringValue = due
        state.record("press", "Save", trackerTitle(i))
    }

    func render() {
        for v in list.arrangedSubviews { list.removeArrangedSubview(v); v.removeFromSuperview() }
        for (i, item) in state.items.enumerated() {
            let row = NSStackView()
            row.orientation = .horizontal
            row.addArrangedSubview(label(item))
            let b = NSButton(title: "Remove", target: self, action: #selector(remove(_:)))
            b.tag = i
            row.addArrangedSubview(b)
            list.addArrangedSubview(row)
        }
        let want = ["eggs", "bread"]
        state.finish(state.items.map { $0.lowercased() } == want)
    }
}

final class Delegate: NSObject, NSApplicationDelegate {
    let controller = Controller()
    var window: NSWindow!

    func applicationDidFinishLaunching(_ note: Notification) {
        let menu = NSMenu()
        let appItem = NSMenuItem()
        menu.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        NSApp.mainMenu = menu
        controller.build()
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 320),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        // Never full screen or minimized: either would move it off the user's Space.
        window.collectionBehavior = [.fullScreenNone]
        window.title = controller.title()
        window.isRestorable = false
        window.contentView = controller.stack
        window.setFrameTopLeftPoint(NSPoint(x: 60, y: (NSScreen.main?.visibleFrame.maxY ?? 800) - 40))
        window.orderFront(nil)
        state.save()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = Delegate()
app.delegate = delegate
app.run()
