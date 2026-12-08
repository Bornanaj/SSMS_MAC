import AppKit
import Foundation
import SQLServerKit
import SwiftUI

/// Headless diagnostic for the query editor's text view.
///
/// Text that never lays out and text that lays out in an invisible colour look
/// identical from the outside, so this reports both: container geometry and glyph
/// counts on one side, resolved foreground/background colours on the other.
///
///     ssms-mac --editor-check
@MainActor
enum EditorCheck {

    static var isRequested: Bool {
        CommandLine.arguments.contains("--editor-check")
    }

    private static let sample = """
    SELECT TOP (10) c.CustomerId, c.FullName, c.Balance
    FROM dbo.Customers AS c
    WHERE c.IsActive = 1 -- only live rows
    ORDER BY c.Balance DESC;
    """

    static func run() -> Int32 {
        var failures: [String] = []

        func check(_ label: String, _ ok: Bool, _ detail: String = "") {
            print("[\(ok ? "PASS" : "FAIL")] \(label)\(detail.isEmpty ? "" : " — \(detail)")")
            if !ok { failures.append(label) }
        }

        for appearanceName in [NSAppearance.Name.aqua, .darkAqua] {
            let isDark = appearanceName == .darkAqua
            print("\n▸ \(isDark ? "dark" : "light") appearance")

            let host = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 500))
            host.appearance = NSAppearance(named: appearanceName)

            // SwiftUI hands NSViewRepresentable a zero-sized scroll view and lays it
            // out afterwards. Building the container at its final size hid a text
            // container that never recovered from a zero starting width, so the
            // diagnostic has to reproduce that ordering exactly.
            let scrollView = NSScrollView()
            let textView = SQLEditorView.makeTextView(wordWrap: false)
            SQLEditorView.install(textView: textView, in: scrollView, wordWrap: false)
            textView.string = sample

            host.addSubview(scrollView)
            scrollView.frame = host.bounds

            host.appearance = NSAppearance(named: appearanceName)
            scrollView.appearance = NSAppearance(named: appearanceName)
            textView.appearance = NSAppearance(named: appearanceName)
            let palette = isDark ? Theme.dark : Theme.light
            let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
            textView.font = font
            textView.palette = palette
            textView.applyPalette(palette, font: font)

            let highlighter = SQLHighlighter(palette: palette, font: font)
            if let storage = textView.textStorage { highlighter.highlight(storage) }

            // Force a layout pass the way a real window would.
            host.layoutSubtreeIfNeeded()
            scrollView.layoutSubtreeIfNeeded()
            guard let layoutManager = textView.layoutManager,
                  let container = textView.textContainer else {
                check("layout manager present", false)
                continue
            }
            layoutManager.ensureLayout(for: container)

            let containerSize = container.containerSize
            let usedRect = layoutManager.usedRect(for: container)
            let glyphCount = layoutManager.numberOfGlyphs

            // A TextKit 2 view whose legacy layoutManager has been touched lays out
            // correctly and composites nothing, so pin the engine explicitly.
            check("uses TextKit 1", textView.textLayoutManager == nil,
                  textView.textLayoutManager == nil ? "NSLayoutManager" : "NSTextLayoutManager")

            // A custom NSRulerView leaves the clip view at full width with a negative
            // bounds origin, and the document view then never composites.
            if let clip = textView.enclosingScrollView?.contentView {
                check("clip view origin is sane",
                      clip.bounds.origin.x == 0 && clip.frame.origin.x == 0,
                      "frame \(NSStringFromRect(clip.frame)) bounds \(NSStringFromRect(clip.bounds))")
            }
            check("no ruler installed",
                  textView.enclosingScrollView?.rulersVisible == false,
                  "rulersVisible = \(textView.enclosingScrollView?.rulersVisible ?? false)")

            check("container has usable width", containerSize.width > 50,
                  String(format: "%.1f", containerSize.width))
            check("glyphs generated", glyphCount >= sample.utf16.count - 5,
                  "\(glyphCount) glyphs for \(sample.utf16.count) characters")
            check("text occupies area", usedRect.width > 100 && usedRect.height > 20,
                  String(format: "%.1f x %.1f", usedRect.width, usedRect.height))

            // Colour contrast: text has to differ from what is painted behind it.
            let background = textView.backgroundColor
            var checkedRuns = 0
            var invisibleRuns: [String] = []
            textView.textStorage?.enumerateAttribute(
                .foregroundColor,
                in: NSRange(location: 0, length: (sample as NSString).length)
            ) { value, range, _ in
                guard let color = value as? NSColor else {
                    invisibleRuns.append("no colour at \(range.location)")
                    return
                }
                checkedRuns += 1
                if contrast(color, background) < 1.6 {
                    let text = (sample as NSString).substring(with: range)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    invisibleRuns.append("\"\(text.prefix(16))\" \(describe(color))")
                }
            }
            check("every run has a foreground colour", checkedRuns > 0, "\(checkedRuns) runs")
            check("no run blends into the background", invisibleRuns.isEmpty,
                  invisibleRuns.prefix(3).joined(separator: "; "))

            // Typing has to inherit a visible colour even before highlighting runs.
            let typingColor = textView.typingAttributes[.foregroundColor] as? NSColor
            check("typing attributes carry a colour", typingColor != nil,
                  typingColor.map(describe) ?? "none")
            if let typingColor {
                check("typed text would be visible",
                      contrast(typingColor, background) >= 1.6,
                      "\(describe(typingColor)) on \(describe(background))")
            }
        }

        // The completion list owns the navigation keys while it is up. macOS stamps
        // the arrow, page and keypad keys with the numericPad and function flags, so
        // a check for "no modifiers" that forgets them hands every arrow key back to
        // the text view, which moves the caret instead of the selection.
        print("\n▸ completion keys")
        let arrowFlags: NSEvent.ModifierFlags = [.numericPad, .function]
        check("down arrow moves the selection",
              CompletionKey.resolve(keyCode: 125, flags: arrowFlags) == .down)
        check("up arrow moves the selection",
              CompletionKey.resolve(keyCode: 126, flags: arrowFlags) == .up)
        check("shift with an arrow still moves the selection",
              CompletionKey.resolve(keyCode: 125, flags: arrowFlags.union(.shift)) == .down)
        check("page down jumps the selection",
              CompletionKey.resolve(keyCode: 121, flags: [.function]) == .pageDown)
        check("page up jumps the selection",
              CompletionKey.resolve(keyCode: 116, flags: [.function]) == .pageUp)
        check("return commits",
              CompletionKey.resolve(keyCode: 36, flags: []) == .commit)
        check("keypad enter commits",
              CompletionKey.resolve(keyCode: 76, flags: [.numericPad]) == .commit)
        check("tab commits",
              CompletionKey.resolve(keyCode: 48, flags: []) == .commit)
        check("escape dismisses",
              CompletionKey.resolve(keyCode: 53, flags: []) == .dismiss)
        check("command-down is left to the editor",
              CompletionKey.resolve(keyCode: 125, flags: arrowFlags.union(.command)) == nil)
        check("a letter is left to the editor",
              CompletionKey.resolve(keyCode: 0, flags: []) == nil)

        // MARK: Audit checks (editor findings ED1-ED8, ED10)
        // Each asserts the correct behaviour, so on the code these were written
        // against it fails. "[SKIP]" lines mean the headless set-up could not reach
        // the state the check needs; they are not failures.
        print("\n▸ audit: editor findings")

        // ED1: Caps Lock is reported as a modifier flag. With it on, the list let
        // every one of its keys through to the editor, and Command-/ did nothing.
        do {
            let capsArrowFlags: NSEvent.ModifierFlags = [.numericPad, .function, .capsLock]
            check("ED1 caps lock: down arrow moves the selection",
                  CompletionKey.resolve(keyCode: 125, flags: capsArrowFlags) == .down)
            check("ED1 caps lock: return commits",
                  CompletionKey.resolve(keyCode: 36, flags: [.capsLock]) == .commit)
            check("ED1 caps lock: tab commits",
                  CompletionKey.resolve(keyCode: 48, flags: [.capsLock]) == .commit)
        }
        do {
            let textView = SQLEditorView.makeTextView(wordWrap: false)
            textView.string = "SELECT 1"
            textView.setSelectedRange(NSRange(location: 0, length: 0))
            if let slash = NSEvent.keyEvent(with: .keyDown, location: .zero,
                                            modifierFlags: [.command, .capsLock],
                                            timestamp: 0, windowNumber: 0, context: nil,
                                            characters: "/", charactersIgnoringModifiers: "/",
                                            isARepeat: false, keyCode: 44) {
                textView.keyDown(with: slash)
                check("ED1 caps lock: command-slash comments the line",
                      textView.string == "-- SELECT 1", textView.string.debugDescription)
            } else {
                print("[SKIP] ED1 command-slash: no key event")
            }
        }

        // ED2: a script saved on Windows ends its lines in "\r\n", which Swift treats
        // as one Character: hasSuffix("\n") is false and "\r" is not whitespace.
        do {
            let textView = SQLEditorView.makeTextView(wordWrap: false)
            textView.string = "SELECT 1\r\nFROM t\r\nWHERE x = 1\r\n"
            let firstTwoLines = ("SELECT 1\r\nFROM t\r\n" as NSString).length
            textView.setSelectedRange(NSRange(location: 0, length: firstTwoLines))
            textView.indentSelection()
            check("ED2 indenting two CRLF lines leaves the third alone",
                  textView.string == "    SELECT 1\r\n    FROM t\r\nWHERE x = 1\r\n",
                  textView.string.debugDescription)
        }
        do {
            let textView = SQLEditorView.makeTextView(wordWrap: false)
            textView.string = "-- SELECT 1\r\n\r\n-- SELECT 2\r\n"
            textView.setSelectedRange(NSRange(location: 0,
                                              length: (textView.string as NSString).length))
            textView.toggleLineComment(nil)
            check("ED2 a CRLF block with a blank line uncomments",
                  textView.string == "SELECT 1\r\n\r\nSELECT 2\r\n",
                  textView.string.debugDescription)
        }
        // The rest of ED2: outdenting and commenting keep each line's own ending, and
        // LF lines and a last line with no break at all still come back as before.
        do {
            func edited(_ text: String, _ edit: (SQLTextView) -> Void) -> String {
                let textView = SQLEditorView.makeTextView(wordWrap: false)
                textView.string = text
                textView.setSelectedRange(NSRange(location: 0, length: (text as NSString).length))
                edit(textView)
                return textView.string
            }
            let commented = edited("SELECT 1\r\n\r\nSELECT 2\r\n") { $0.toggleLineComment(nil) }
            check("ED2 commenting CRLF lines leaves the blank one alone",
                  commented == "-- SELECT 1\r\n\r\n-- SELECT 2\r\n", commented.debugDescription)
            let outdented = edited("    SELECT 1\r\n\tFROM t\r\n") { $0.outdentSelection() }
            check("ED2 outdenting CRLF lines keeps their endings",
                  outdented == "SELECT 1\r\nFROM t\r\n", outdented.debugDescription)
            let unterminated = edited("SELECT 1\nFROM t") { $0.indentSelection() }
            check("ED2 indenting LF lines and a last line with no break",
                  unterminated == "    SELECT 1\n    FROM t", unterminated.debugDescription)
            let mixed = edited("SELECT 1\r\nFROM t\nWHERE x = 1") { $0.toggleLineComment(nil) }
            check("ED2 commenting mixed endings keeps each line's own",
                  mixed == "-- SELECT 1\r\n-- FROM t\n-- WHERE x = 1", mixed.debugDescription)
        }

        // ED3: uncommenting removed the first character of the line, not the space
        // after "--", so a tab-indented line kept a stray space.
        do {
            let textView = SQLEditorView.makeTextView(wordWrap: false)
            textView.string = "\tSELECT 1"
            textView.setSelectedRange(NSRange(location: 0, length: 0))
            textView.toggleLineComment(nil)
            textView.toggleLineComment(nil)
            check("ED3 comment then uncomment restores a tab-indented line",
                  textView.string == "\tSELECT 1", textView.string.debugDescription)
        }

        // ED4: the word a completion replaces stops at "[" and at a ZWNJ.
        do {
            let window = AuditEditorHost.window()
            let textView = AuditEditorHost.textView(in: window)
            let stub = AuditCompletionStub(items: [])
            withExtendedLifetime((window, stub)) {
                textView.sqlDelegate = stub

                let spaced = "Order Details"
                stub.items = [AuditCompletionStub.table(spaced)]
                textView.string = "SELECT * FROM [Ord"
                textView.setSelectedRange(NSRange(location: (textView.string as NSString).length,
                                                  length: 0))
                textView.showCompletions(force: true)
                if textView.completionPanel.selectedItem?.label == spaced {
                    textView.commitCompletion()
                    check("ED4 completing after an opening bracket does not double it",
                          textView.string == "SELECT * FROM [Order Details]",
                          textView.string.debugDescription)
                } else {
                    print("[SKIP] ED4 bracket: the list did not offer \(spaced)")
                }
                textView.completionPanel.hide()

                // مشتری‌ها: "customers", with the zero-width non-joiner Persian puts
                // before the plural suffix. Typed so far: مشتری‌ه
                let persian = "\u{0645}\u{0634}\u{062A}\u{0631}\u{06CC}\u{200C}\u{0647}\u{0627}"
                let typed = "\u{0645}\u{0634}\u{062A}\u{0631}\u{06CC}\u{200C}\u{0647}"
                stub.items = [AuditCompletionStub.table(persian)]
                textView.string = "SELECT * FROM " + typed
                textView.setSelectedRange(NSRange(location: (textView.string as NSString).length,
                                                  length: 0))
                textView.showCompletions(force: true)
                if textView.completionPanel.selectedItem?.label == persian {
                    textView.commitCompletion()
                    check("ED4 completing a Persian name with a ZWNJ replaces the whole word",
                          textView.string == "SELECT * FROM [\(persian)]",
                          textView.string.debugDescription)
                } else {
                    print("[SKIP] ED4 ZWNJ: the list did not offer the Persian table")
                }
                textView.completionPanel.hide()

                // A regular name after "[" goes in bracketed, keeping the alias the
                // engine adds after it, and a "]" already at the caret is not doubled.
                stub.items = [CompletionItem(id: "table:Orders", label: "Orders", kind: .table,
                                             detail: "dbo.Orders", documentation: "",
                                             insertText: "Orders AS o", sortPriority: 100)]
                for (typed, caretFromEnd) in [("SELECT * FROM [Ord", 0), ("SELECT * FROM [Ord]", 1)] {
                    textView.string = typed
                    textView.setSelectedRange(NSRange(location: (typed as NSString).length - caretFromEnd,
                                                      length: 0))
                    textView.showCompletions(force: true)
                    if textView.completionPanel.selectedItem?.label == "Orders" {
                        textView.commitCompletion()
                        check("ED4 completing a regular name in \(typed.debugDescription) brackets it",
                              textView.string == "SELECT * FROM [Orders] AS o",
                              textView.string.debugDescription)
                    } else {
                        print("[SKIP] ED4 regular name: the list did not offer Orders")
                    }
                    textView.completionPanel.hide()
                }

                // A table outside dbo is inserted schema-qualified, which already names
                // it completely: it replaces the "[" as it is, never bracketed whole.
                stub.items = [CompletionItem(id: "table:sales.Orders", label: "Orders", kind: .table,
                                             detail: "sales.Orders", documentation: "",
                                             insertText: "sales.Orders AS o", sortPriority: 140)]
                for (typed, caretFromEnd) in [("SELECT * FROM [Ord", 0), ("SELECT * FROM [Ord]", 1)] {
                    textView.string = typed
                    textView.setSelectedRange(NSRange(location: (typed as NSString).length - caretFromEnd,
                                                      length: 0))
                    textView.showCompletions(force: true)
                    if textView.completionPanel.selectedItem?.label == "Orders" {
                        textView.commitCompletion()
                        check("ED4 a schema-qualified table in \(typed.debugDescription) replaces the bracket",
                              textView.string == "SELECT * FROM sales.Orders AS o",
                              textView.string.debugDescription)
                    } else {
                        print("[SKIP] ED4 schema-qualified: the list did not offer Orders")
                    }
                    textView.completionPanel.hide()
                }
            }
        }

        // ED5: replacing the scroll view's document view (selecting another tab,
        // Command-N) never sends resignFirstResponder, so the list stayed up.
        do {
            let window = AuditEditorHost.window()
            let scrollView = NSScrollView()
            let container = EditorContainerView(scrollView: scrollView)
            window.contentView = container
            container.layoutSubtreeIfNeeded()
            let first = QueryTab(title: "one.sql", text: "SEL")
            let second = QueryTab(title: "two.sql", text: "SELECT 2")
            let coordinator = SQLEditorView.Coordinator(
                tab: first, settings: AppSettings.shared,
                onExecute: {}, onExecuteSelection: {}, onCancel: {})
            withExtendedLifetime((window, container, coordinator)) {
                coordinator.container = container
                coordinator.show(first, focus: false)
                guard let firstView = first.editorTextView else {
                    print("[SKIP] ED5: no editor was built")
                    return
                }
                let item = CompletionItem(id: "keyword:SELECT", label: "SELECT", kind: .keyword,
                                          detail: "", documentation: "", insertText: "SELECT",
                                          sortPriority: 0)
                firstView.completionPanel.show(entries: [CompletionEntry(item: item,
                                                                         positions: [0, 1, 2])],
                                               below: NSRect(x: 10, y: 10, width: 1, height: 16),
                                               in: firstView)
                if firstView.completionPanel.isVisible {
                    coordinator.show(second, focus: false)
                    check("ED5 switching tabs closes the previous tab's completion list",
                          !firstView.completionPanel.isVisible)
                } else {
                    print("[SKIP] ED5: the completion panel could not be shown headless")
                }
                firstView.completionPanel.hide()
            }
        }
        // ED5, closing the last tab: the whole editor leaves the window and the text
        // view keeps its superview, so only the window change reaches it.
        do {
            let window = AuditEditorHost.window()
            let textView = AuditEditorHost.textView(in: window)
            withExtendedLifetime(window) {
                let item = CompletionItem(id: "keyword:SELECT", label: "SELECT", kind: .keyword,
                                          detail: "", documentation: "", insertText: "SELECT",
                                          sortPriority: 0)
                textView.completionPanel.show(entries: [CompletionEntry(item: item, positions: [])],
                                              below: NSRect(x: 10, y: 10, width: 1, height: 16),
                                              in: textView)
                if textView.completionPanel.isVisible {
                    textView.enclosingScrollView?.removeFromSuperview()
                    check("ED5 taking the editor out of the window closes its list",
                          !textView.completionPanel.isVisible)
                } else {
                    print("[SKIP] ED5 teardown: the completion panel could not be shown headless")
                }
                textView.completionPanel.hide()
            }
        }

        // ED6: the find bar belongs to the shared scroll view, so after a tab switch
        // it still drives the previous tab's editor, which still reports to the
        // coordinator as if it were the visible one.
        do {
            let window = AuditEditorHost.window()
            let scrollView = NSScrollView()
            let container = EditorContainerView(scrollView: scrollView)
            window.contentView = container
            container.layoutSubtreeIfNeeded()
            let first = QueryTab(title: "one.sql", text: "alpha beta alpha")
            let second = QueryTab(title: "two.sql", text: "gamma delta")
            let coordinator = SQLEditorView.Coordinator(
                tab: first, settings: AppSettings.shared,
                onExecute: {}, onExecuteSelection: {}, onCancel: {})
            withExtendedLifetime((window, container, coordinator)) {
                coordinator.container = container
                coordinator.show(first, focus: false)
                guard let firstView = first.editorTextView else {
                    print("[SKIP] ED6: no editor was built")
                    return
                }
                let find = NSMenuItem(title: "Find",
                                      action: #selector(NSTextView.performTextFinderAction(_:)),
                                      keyEquivalent: "")
                find.tag = NSTextFinder.Action.showFindInterface.rawValue
                firstView.performTextFinderAction(find)
                let barShown = scrollView.isFindBarVisible
                let bar = scrollView.findBarView
                coordinator.show(second, focus: false)
                if barShown {
                    check("ED6 the find bar does not stay bound to the previous tab",
                          !scrollView.isFindBarVisible || scrollView.findBarView !== bar)
                } else {
                    print("[SKIP] ED6 find bar: it could not be shown headless")
                }
                check("ED6 a hidden tab's editor stays out of the visible tab's undo history",
                      firstView.undoManager !== second.undoManager)
            }
        }

        // ED7: a caret moved by anything but typing (a click, Go To Line, F2) left the
        // list open, and the refresh then re-showed it, unfiltered, at the new caret;
        // Return there inserted a completion instead of a line break.
        do {
            let window = AuditEditorHost.window()
            let textView = AuditEditorHost.textView(in: window)
            let stub = AuditCompletionStub(items: ["SELECT", "SET", "FROM", "WHERE"].map {
                CompletionItem(id: "keyword:\($0)", label: $0, kind: .keyword, detail: "",
                               documentation: "", insertText: $0, sortPriority: 400)
            })
            withExtendedLifetime((window, stub)) {
                textView.sqlDelegate = stub
                textView.string = "SEL\nFROM t;\n"
                textView.setSelectedRange(NSRange(location: 3, length: 0))
                textView.showCompletions(force: false)
                if textView.completionPanel.isVisible {
                    // A click at the end of the next line, then the answer for it.
                    textView.setSelectedRange(NSRange(location: ("SEL\nFROM t;" as NSString).length,
                                                      length: 0))
                    textView.completionsDidUpdate()
                    check("ED7 moving the caret away closes the completion list",
                          !textView.completionPanel.isVisible,
                          "still showing \(textView.completionPanel.entries.count) entries")
                } else {
                    print("[SKIP] ED7: the completion panel could not be shown headless")
                }
                textView.completionPanel.hide()
            }
        }
        // ED7, the other side: typing on in the word keeps the list, and a request
        // still on its way when the caret moves away does not reopen it at the click.
        do {
            let window = AuditEditorHost.window()
            let textView = AuditEditorHost.textView(in: window)
            let keywords = ["SELECT", "SET", "FROM", "WHERE"].map {
                CompletionItem(id: "keyword:\($0)", label: $0, kind: .keyword, detail: "",
                               documentation: "", insertText: $0, sortPriority: 400)
            }
            let stub = AuditCompletionStub(items: keywords)
            withExtendedLifetime((window, stub)) {
                textView.sqlDelegate = stub
                textView.string = "SE\nFROM t;\n"
                textView.setSelectedRange(NSRange(location: 2, length: 0))
                textView.showCompletions(force: false)
                if textView.completionPanel.isVisible {
                    textView.insertText("L", replacementRange: textView.selectedRange())
                    check("ED7 typing on in the same word keeps the list open",
                          textView.completionPanel.isVisible)
                } else {
                    print("[SKIP] ED7 typing: the completion panel could not be shown headless")
                }
                textView.completionPanel.hide()

                window.makeFirstResponder(textView)
                if window.firstResponder === textView {
                    stub.items = []
                    textView.setSelectedRange(NSRange(location: 3, length: 0))
                    textView.showCompletions(force: true)    // nothing yet: it waits
                    textView.setSelectedRange(NSRange(location: ("SEL\nFROM t" as NSString).length,
                                                      length: 0))
                    stub.items = keywords
                    textView.completionsDidUpdate()
                    check("ED7 an answer landing after the caret moved away stays closed",
                          !textView.completionPanel.isVisible,
                          "showing \(textView.completionPanel.entries.count) entries")
                } else {
                    print("[SKIP] ED7 pending: the editor could not take focus headless")
                }
                textView.completionPanel.hide()
            }
        }

        // ED8: the empty line after a trailing line break is the extra line fragment,
        // which has no glyphs, so the gutter never numbered it.
        do {
            let twoLines = AuditEditorHost.gutterNumberCount("SELECT 1\nSELECT 2")
            if twoLines == 2 {
                let trailing = AuditEditorHost.gutterNumberCount("SELECT 1\n")
                check("ED8 the empty last line gets a line number", trailing == 2,
                      "\(trailing) numbers drawn for two lines")
            } else {
                print("[SKIP] ED8: counted \(twoLines) numbers for a two-line script")
            }
        }

        // ED10: the menu's tab commands acted on the main window's tab whichever window
        // was in front. They now act only while the window holding its editor, or one
        // attached to it, is key. Which window is key is the GUI's to say; the choice
        // made from it is checked here.
        do {
            let main = AuditEditorHost.window()
            let other = AuditEditorHost.window()
            let attached = AuditEditorHost.window()
            let tab = QueryTab(title: "one.sql", text: "SELECT 1")
            tab.editorTextView = AuditEditorHost.textView(in: main)
            main.addChildWindow(attached, ordered: .above)
            withExtendedLifetime((main, other, attached)) {
                check("ED10 the tab answers while its window is key",
                      AppCommands.tab(tab, ifShownIn: main) === tab)
                if attached.parent === main {
                    check("ED10 a window attached to the tab's window still counts",
                          AppCommands.tab(tab, ifShownIn: attached) === tab)
                } else {
                    print("[SKIP] ED10 attached window: it could not be attached headless")
                }
                check("ED10 no tab answers while another window is key",
                      AppCommands.tab(tab, ifShownIn: other) == nil)
                check("ED10 no tab answers when no window is key",
                      AppCommands.tab(tab, ifShownIn: nil) == nil)
                main.removeChildWindow(attached)
            }
        }

        // ED10 on the real path: SQLEditorView puts the tab's text view in place, as the
        // query window does, and a tab switch parks the previous tab's view. The tab on
        // screen must answer for its window, or Command-R and Command-S would do nothing.
        do {
            let window = AuditEditorHost.window()
            let first = QueryTab(title: "one.sql", text: "SELECT 1")
            let second = QueryTab(title: "two.sql", text: "SELECT 2")
            func editor(_ tab: QueryTab) -> SQLEditorView {
                SQLEditorView(tab: tab, settings: AppSettings.shared,
                              onExecute: {}, onExecuteSelection: {}, onCancel: {})
            }
            let host = NSHostingView(rootView: editor(first))
            host.frame = NSRect(x: 0, y: 0, width: 700, height: 400)
            window.contentView = host
            withExtendedLifetime(window) {
                host.layoutSubtreeIfNeeded()
                if first.editorTextView == nil {
                    print("[SKIP] ED10 real path: SwiftUI did not build the editor headless")
                } else {
                    check("ED10 the tab SQLEditorView shows answers for its window",
                          AppCommands.tab(first, ifShownIn: window) === first)
                    host.rootView = editor(second)
                    host.layoutSubtreeIfNeeded()
                    check("ED10 after a tab switch the tab on screen answers",
                          AppCommands.tab(second, ifShownIn: window) === second)
                    check("ED10 after a tab switch the parked tab does not",
                          AppCommands.tab(first, ifShownIn: window) == nil)
                }
            }
        }

        runDataEditorChecks(check)
        print("")
        if failures.isEmpty {
            print("EDITOR CHECK PASSED")
            return 0
        }
        print("EDITOR CHECK FAILED: \(failures.joined(separator: ", "))")
        return 1
    }

    /// WCAG relative luminance ratio, resolved through the view's appearance so
    /// dynamic system colours report what will actually be drawn.
    private static func contrast(_ a: NSColor, _ b: NSColor) -> CGFloat {
        let lhs = luminance(a)
        let rhs = luminance(b)
        return (max(lhs, rhs) + 0.05) / (min(lhs, rhs) + 0.05)
    }

    private static func luminance(_ color: NSColor) -> CGFloat {
        guard let rgb = color.usingColorSpace(.sRGB) else { return 0.5 }
        func channel(_ value: CGFloat) -> CGFloat {
            value <= 0.03928 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(rgb.redComponent)
            + 0.7152 * channel(rgb.greenComponent)
            + 0.0722 * channel(rgb.blueComponent)
    }

    private static func describe(_ color: NSColor) -> String {
        guard let rgb = color.usingColorSpace(.sRGB) else { return "\(color)" }
        return String(format: "#%02X%02X%02X",
                      Int(rgb.redComponent * 255), Int(rgb.greenComponent * 255),
                      Int(rgb.blueComponent * 255))
    }
}


// MARK: - Audit check helpers

/// Off-screen hosts for the audit checks: the completion panel and the find bar
/// need a window, and nothing here should appear on screen.
@MainActor
enum AuditEditorHost {
    static func window() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 700, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }

    static func textView(in window: NSWindow) -> SQLTextView {
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 700, height: 400))
        let textView = SQLEditorView.makeTextView(wordWrap: false)
        SQLEditorView.install(textView: textView, in: scrollView, wordWrap: false)
        textView.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        window.contentView = scrollView
        return textView
    }

    /// How many line numbers the gutter draws for `text`, counted as separate bands
    /// of rows that hold anything but the gutter's background colour.
    static func gutterNumberCount(_ text: String) -> Int {
        let window = window()
        let textView = textView(in: window)
        return withExtendedLifetime(window) { () -> Int in
            textView.string = text
            if let container = textView.textContainer {
                textView.layoutManager?.ensureLayout(for: container)
            }
            let gutter = LineNumberGutterView(frame: NSRect(x: 0, y: 0, width: 44, height: 200))
            gutter.textView = textView
            guard let rep = gutter.bitmapImageRepForCachingDisplay(in: gutter.bounds) else { return -1 }
            gutter.cacheDisplay(in: gutter.bounds, to: rep)
            guard let background = rep.colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB) else { return -1 }
            var bands = 0
            var inBand = false
            for y in 0..<rep.pixelsHigh {
                var ink = false
                for x in 0..<rep.pixelsWide {
                    guard let colour = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    let distance = abs(colour.redComponent - background.redComponent)
                        + abs(colour.greenComponent - background.greenComponent)
                        + abs(colour.blueComponent - background.blueComponent)
                    if distance > 0.3 { ink = true; break }
                }
                if ink && !inBand { bands += 1 }
                inBand = ink
            }
            return bands
        }
    }
}

/// Stands in for the editor's coordinator: hands the text view a fixed candidate list.
@MainActor
final class AuditCompletionStub: SQLTextViewDelegate {
    var items: [CompletionItem]

    init(items: [CompletionItem]) {
        self.items = items
    }

    /// A table the way the completion engine offers one: a name that is not a regular
    /// identifier is inserted in brackets.
    static func table(_ name: String) -> CompletionItem {
        CompletionItem(id: "table:\(name)", label: name, kind: .table, detail: "dbo.\(name)",
                       documentation: "", insertText: "[\(name)]", sortPriority: 100)
    }

    func sqlTextViewDidRequestExecute(_ textView: SQLTextView) {}
    func sqlTextViewDidRequestExecuteSelection(_ textView: SQLTextView) {}
    func sqlTextViewDidRequestCancel(_ textView: SQLTextView) {}
    func sqlTextViewCompletionCandidates(_ textView: SQLTextView) -> [CompletionItem] { items }
    func sqlTextViewCompletionMessage(_ textView: SQLTextView) -> String? { nil }
    func sqlTextViewDidRequestExpandWildcards(_ textView: SQLTextView) {}
    func sqlTextViewDidChangeCaret(_ textView: SQLTextView) {}
}
