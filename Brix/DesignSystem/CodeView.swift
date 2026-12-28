import SwiftUI
import AppKit

/// Git gutter mark: lines are 1-based and inclusive.
struct GutterMark: Hashable {
    var lines: ClosedRange<Int>
    var status: GitStatus
}

/// NSTextView-based code view with line numbers, a git gutter and syntax
/// highlighting. Read-only unless `text` is a writable binding.
struct CodeView: NSViewRepresentable {
    var text: String
    var language: SyntaxLanguage
    var editable = false
    var onChange: ((String) -> Void)? = nil
    var marks: [GutterMark] = []
    /// Lines (1-based) to tint, used for "Claude is editing this block".
    var highlight: ClosedRange<Int>? = nil
    var highlightColor: Color = Theme.violet
    var fontSize: CGFloat = 12.5
    var lineHeight: CGFloat = 20
    var background: Color = Theme.editor
    var onCursor: ((Int, Int) -> Void)? = nil
    var onRun: (() -> Void)? = nil
    /// Caret position as a UTF-16 offset into `text`.
    var onCaret: ((Int) -> Void)? = nil
    /// The selection (or caret) and the text it's in.
    var onSelection: ((NSRange, String) -> Void)? = nil
    /// Lines (1-based) that start a runnable statement: a green ▶ in the gutter.
    var runLines: Set<Int> = []
    var onRunLine: ((Int) -> Void)? = nil
    /// Tab key; return true when handled (e.g. accepting a suggestion).
    var onTab: (() -> Bool)? = nil
    /// A line (1-based) to select and bring to the middle, once.
    var jump: Int? = nil
    var onJumped: (() -> Void)? = nil
    /// What could be typed at the caret, asked after each typed character.
    var completions: ((String, Int) -> (range: NSRange, items: [Completion])?)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = true
        scroll.backgroundColor = NSColor(background)
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        guard let tv = scroll.documentView as? NSTextView else { return scroll }
        let replacement = CodeTextView(frame: tv.frame)
        replacement.autoresizingMask = tv.autoresizingMask
        replacement.minSize = tv.minSize
        replacement.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        replacement.isVerticallyResizable = true
        replacement.isHorizontallyResizable = true
        replacement.textContainer?.widthTracksTextView = false
        replacement.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        scroll.documentView = replacement
        let textView = replacement
        textView.onRun = onRun
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.drawsBackground = true
        textView.backgroundColor = NSColor(background)
        textView.insertionPointColor = NSColor(AccentChoice.lime.color)
        textView.selectedTextAttributes = [.backgroundColor: NSColor.white.withAlphaComponent(0.12)]
        textView.textContainerInset = NSSize(width: 10, height: 10)
        textView.delegate = context.coordinator
        let para = NSMutableParagraphStyle()
        para.minimumLineHeight = lineHeight
        para.maximumLineHeight = lineHeight
        textView.defaultParagraphStyle = para
        textView.typingAttributes = [.font: NSFont.code(ofSize: fontSize, weight: .regular),
                                     .foregroundColor: NSColor(Theme.text), .paragraphStyle: para]

        let ruler = LineNumberRuler(textView: textView)
        scroll.verticalRulerView = ruler
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = true
        context.coordinator.ruler = ruler
        context.coordinator.textView = textView
        apply(to: textView, ruler: ruler, force: true)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let tv = context.coordinator.textView, let ruler = context.coordinator.ruler else { return }
        context.coordinator.parent = self
        (tv as? CodeTextView)?.onRun = onRun
        (tv as? CodeTextView)?.onTab = onTab
        (tv as? CodeTextView)?.completions = completions
        ruler.onRunLine = onRunLine
        scroll.backgroundColor = NSColor(background)
        tv.backgroundColor = NSColor(background)
        apply(to: tv, ruler: ruler, force: false)
    }

    private func apply(to tv: NSTextView, ruler: LineNumberRuler, force: Bool) {
        tv.isEditable = editable
        tv.isSelectable = true
        ruler.marks = marks
        ruler.runLines = runLines
        ruler.lineHeight = lineHeight
        if force || (tv.string != text && !(editable && tv.window?.firstResponder === tv && tv.string == text)) {
            if tv.string != text || force {
                let selected = tv.selectedRanges
                tv.textStorage?.setAttributedString(styled(text))
                ruler.invalidateLines()
                if editable { tv.selectedRanges = selected.filter { $0.rangeValue.upperBound <= (text as NSString).length } }
            }
        }
        (tv as? CodeTextView)?.highlightLines = highlight
        (tv as? CodeTextView)?.highlightColor = NSColor(highlightColor)
        tv.needsDisplay = true
        ruler.needsDisplay = true
        // After this update: the view may not have its size yet, and onJumped changes state.
        if let jump { DispatchQueue.main.async { [weak tv] in if let tv { Self.show(line: jump, in: tv) }; onJumped?() } }
    }

    static func show(line: Int, in tv: NSTextView) {
        guard let r = range(ofLine: line, in: tv.string as NSString) else { return }
        tv.window?.makeFirstResponder(tv)
        tv.setSelectedRange(r)
        guard let lm = tv.layoutManager, let tc = tv.textContainer, let clip = tv.enclosingScrollView?.contentView else { return }
        let box = lm.boundingRect(forGlyphRange: lm.glyphRange(forCharacterRange: r, actualCharacterRange: nil), in: tc)
        let y = min(max(box.midY + tv.textContainerInset.height - clip.bounds.height / 2, 0), max(tv.frame.height - clip.bounds.height, 0))
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y))
        tv.enclosingScrollView?.reflectScrolledClipView(clip)
    }

    /// A line's characters without its line break; nil past the end of the text.
    static func range(ofLine line: Int, in s: NSString) -> NSRange? {
        var at = 0
        for _ in 1..<max(line, 1) {
            let r = s.lineRange(for: NSRange(location: at, length: 0))
            guard NSMaxRange(r) > at, NSMaxRange(r) < s.length || (s.length > 0 && s.character(at: s.length - 1) == 10) else { return nil }
            at = NSMaxRange(r)
        }
        var end = 0
        s.getLineStart(nil, end: nil, contentsEnd: &end, for: NSRange(location: at, length: 0))
        return NSRange(location: at, length: end - at)
    }

    func styled(_ s: String) -> NSAttributedString {
        var theme = SyntaxTheme()
        theme.font = NSFont.code(ofSize: fontSize, weight: .regular)
        let a = NSMutableAttributedString(attributedString: SyntaxHighlighter.highlight(s, language: language, theme: theme))
        let para = NSMutableParagraphStyle()
        para.minimumLineHeight = lineHeight
        para.maximumLineHeight = lineHeight
        a.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: a.length))
        return a
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: CodeView
        weak var textView: NSTextView?
        weak var ruler: LineNumberRuler?
        private var rehighlight: DispatchWorkItem?

        init(_ p: CodeView) { parent = p }

        func textDidChange(_ notification: Notification) {
            guard let tv = textView else { return }
            let s = tv.string
            parent.onChange?(s)
            ruler?.needsDisplay = true
            // Big files keep the colours from load: re-highlighting them on
            // every pause would stall typing.
            guard (s as NSString).length <= 200_000 else { rehighlight?.cancel(); return }
            scheduleHighlight()
        }

        /// Live highlighting, debounced so typing stays smooth. Only attributes
        /// change, so the text, selection and undo stay as they are.
        private func scheduleHighlight() {
            rehighlight?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, let tv = self.textView, let ts = tv.textStorage else { return }
                // An input method composing text owns its attributes; try again after.
                if tv.hasMarkedText() { self.scheduleHighlight(); return }
                let styled = self.parent.styled(tv.string)
                guard styled.length == ts.length else { return }
                ts.beginEditing()
                styled.enumerateAttributes(in: NSRange(location: 0, length: styled.length)) { attrs, r, _ in ts.setAttributes(attrs, range: r) }
                ts.endEditing()
            }
            rehighlight = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let tv = textView else { return }
            let loc = tv.selectedRange().location
            parent.onCaret?(loc)
            parent.onSelection?(tv.selectedRange(), tv.string)
            guard let cb = parent.onCursor else { return }
            let prefix = (tv.string as NSString).substring(to: min(loc, (tv.string as NSString).length))
            let line = prefix.reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
            let col = loc - ((prefix as NSString).range(of: "\n", options: .backwards).location == NSNotFound ? 0 : (prefix as NSString).range(of: "\n", options: .backwards).location + 1) + 1
            cb(line, col)
        }
    }
}

struct Completion: Equatable {
    enum Kind: String { case table = "T", column = "C", keyword = "K", schema = "S" }
    var insert: String
    var kind: Kind
    var note = ""
}

/// The list under the caret: ↑↓ to choose, Tab or Return to take, Esc to close.
final class CompletionPopup: NSView {
    static let row: CGFloat = 22
    let items: [Completion], range: NSRange
    private let rows: Int, take: () -> Void
    private var index = 0, top = 0
    var selected: Completion { items[index] }

    init(items: [Completion], range: NSRange, rows: Int, take: @escaping () -> Void) {
        (self.items, self.range, self.rows, self.take) = (items, range, rows, take)
        super.init(frame: NSRect(x: 0, y: 0, width: 320, height: CGFloat(rows) * Self.row + 8))
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        layer?.zPosition = 10
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    func move(_ by: Int) {
        index = (index + by + items.count) % items.count
        top = min(max(top, index - rows + 1), index)
        needsDisplay = true
    }

    override func updateLayer() {}
    override var wantsUpdateLayer: Bool { false }

    override func draw(_ dirty: NSRect) {
        NSColor(Theme.menu).setFill(); bounds.fill()
        layer?.borderColor = NSColor(Theme.controlStroke).cgColor
        for i in 0..<rows {
            guard items.indices.contains(top + i) else { break }
            let c = items[top + i], r = NSRect(x: 4, y: 4 + CGFloat(i) * Self.row, width: bounds.width - 8, height: Self.row)
            if top + i == index { NSColor(Color.white(0.10)).setFill(); NSBezierPath(roundedRect: r, xRadius: 5, yRadius: 5).fill() }
            let tint: Color = switch c.kind { case .table: Theme.blue; case .column: Theme.green; case .keyword: Theme.violet; case .schema: Theme.amber }
            (c.kind.rawValue as NSString).draw(at: NSPoint(x: r.minX + 7, y: r.minY + 4), withAttributes: [.font: NSFont.systemFont(ofSize: 11, weight: .bold), .foregroundColor: NSColor(tint)])
            let note = c.note as NSString, small: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor(Theme.text3)]
            let w = min(note.size(withAttributes: small).width, 120)
            note.draw(in: NSRect(x: r.maxX - w - 7, y: r.minY + 4, width: w, height: 15), withAttributes: small)
            let para = NSMutableParagraphStyle(); para.lineBreakMode = .byTruncatingTail
            (c.insert as NSString).draw(in: NSRect(x: r.minX + 24, y: r.minY + 3, width: r.width - 38 - w, height: 16),
                                        withAttributes: [.font: NSFont.code(ofSize: 12, weight: .regular), .foregroundColor: NSColor(Theme.text), .paragraphStyle: para])
        }
    }

    override func mouseDown(with event: NSEvent) {
        let i = top + Int((convert(event.locationInWindow, from: nil).y - 4) / Self.row)
        guard items.indices.contains(i) else { return }
        index = i
        take()
    }

    override func scrollWheel(with event: NSEvent) {
        top = min(max(top - Int(event.scrollingDeltaY.rounded()).signum(), 0), max(items.count - rows, 0))
        needsDisplay = true
    }
}

/// Text view that tints a block of lines and runs on ⌘↩.
final class CodeTextView: NSTextView {
    var highlightLines: ClosedRange<Int>?
    var highlightColor = NSColor.systemPurple
    var onRun: (() -> Void)?
    var onTab: (() -> Bool)?
    var completions: ((String, Int) -> (range: NSRange, items: [Completion])?)?
    private(set) var popup: CompletionPopup?

    override func insertText(_ s: Any, replacementRange: NSRange) {
        super.insertText(s, replacementRange: replacementRange)
        suggest()
    }

    override func deleteBackward(_ sender: Any?) {
        super.deleteBackward(sender)
        if popup != nil { suggest() }
    }

    override func setSelectedRanges(_ r: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        super.setSelectedRanges(r, affinity: affinity, stillSelecting: stillSelecting)
        if let p = popup, let at = r.first?.rangeValue, at.length > 0 || at.location < p.range.location || at.location > NSMaxRange(p.range) + 1 { dismissPopup() }
    }

    override func resignFirstResponder() -> Bool { dismissPopup(); return super.resignFirstResponder() }

    func dismissPopup() { popup?.removeFromSuperview(); popup = nil }

    func suggest() {
        dismissPopup()
        let sel = selectedRange()
        guard let completions, sel.length == 0, !hasMarkedText(), let found = completions(string, sel.location), !found.items.isEmpty, let lm = layoutManager, let tc = textContainer else { return }
        let glyph = lm.glyphIndexForCharacter(at: max(found.range.location - (found.range.location == (string as NSString).length ? 1 : 0), 0))
        var box = lm.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: tc)
        if found.range.location == (string as NSString).length { box.origin.x = box.maxX }
        let below = visibleRect.maxY - (box.maxY + textContainerInset.height), above = box.minY + textContainerInset.height - visibleRect.minY
        let rows = min(found.items.count, 8, max(2, Int((max(below, above) - 8) / CompletionPopup.row)))
        let p = CompletionPopup(items: found.items, range: found.range, rows: rows) { [weak self] in self?.accept() }
        let y = below >= p.frame.height || below >= above ? box.maxY + textContainerInset.height + 2 : box.minY + textContainerInset.height - p.frame.height - 2
        p.setFrameOrigin(NSPoint(x: max(visibleRect.minX, min(box.minX + textContainerInset.width, visibleRect.maxX - p.frame.width - 4)), y: y))
        addSubview(p)
        popup = p
    }

    private func accept() {
        guard let p = popup else { return }
        let range = NSRange(location: p.range.location, length: selectedRange().location - p.range.location)
        dismissPopup()
        // As typing, so it can be undone and is saved; not through insertText, which would suggest again.
        if shouldChangeText(in: range, replacementString: p.selected.insert) {
            replaceCharacters(in: range, with: p.selected.insert)
            didChangeText()
        }
    }

    override func keyDown(with event: NSEvent) {
        if let popup, event.modifierFlags.intersection([.command, .option, .control]).isEmpty {
            switch event.keyCode {
            case 125: popup.move(1); return
            case 126: popup.move(-1); return
            case 36, 48: accept(); return
            case 53: dismissPopup(); return
            default: break
            }
        }
        if event.keyCode == 48, event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty, onTab?() == true { return }
        if event.modifierFlags.contains(.command), event.keyCode == 36, let onRun {
            onRun()
            return
        }
        super.keyDown(with: event)
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard let lines = highlightLines, let lm = layoutManager, let tc = textContainer else { return }
        let ns = string as NSString
        var lineStart = 0, line = 1
        var startLoc: Int?, endLoc = ns.length
        while lineStart <= ns.length {
            let r = ns.lineRange(for: NSRange(location: min(lineStart, ns.length), length: 0))
            if line == lines.lowerBound { startLoc = r.location }
            if line == lines.upperBound { endLoc = NSMaxRange(r); break }
            if NSMaxRange(r) >= ns.length { break }
            lineStart = NSMaxRange(r)
            line += 1
        }
        guard let s = startLoc else { return }
        let glyphs = lm.glyphRange(forCharacterRange: NSRange(location: s, length: max(0, endLoc - s)), actualCharacterRange: nil)
        var box = lm.boundingRect(forGlyphRange: glyphs, in: tc)
        box.origin.x = 0
        box.size.width = bounds.width
        box.origin.y += textContainerInset.height
        highlightColor.withAlphaComponent(0.07).setFill()
        box.fill()
        highlightColor.setFill()
        NSRect(x: 0, y: box.minY, width: 2, height: box.height).fill()
    }
}

/// Line numbers plus git gutter bars.
final class LineNumberRuler: NSRulerView {
    weak var textView: NSTextView?
    var marks: [GutterMark] = []
    var runLines: Set<Int> = []
    var onRunLine: ((Int) -> Void)?
    var lineHeight: CGFloat = 20
    /// Where each drawn line sat, for clicks on a ▶.
    private var drawn: [(line: Int, minY: CGFloat, maxY: CGFloat)] = []

    init(textView: NSTextView) {
        self.textView = textView
        super.init(scrollView: textView.enclosingScrollView, orientation: .verticalRuler)
        ruleThickness = 54
        // No separator line, and nothing drawn outside the gutter (it showed through
        // the breadcrumb above the scroll view).
        clipsToBounds = true
        NotificationCenter.default.addObserver(self, selector: #selector(redraw), name: NSView.boundsDidChangeNotification, object: textView.enclosingScrollView?.contentView)
        NotificationCenter.default.addObserver(self, selector: #selector(textChanged), name: NSText.didChangeNotification, object: textView)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    deinit { NotificationCenter.default.removeObserver(self) }

    @objc private func redraw() { needsDisplay = true }
    @objc private func textChanged() { invalidateLines(); needsDisplay = true }

    /// Where each line starts (UTF-16 offsets), built once per edit instead of
    /// counting from the top on every scroll.
    /// Kept with the text length it was built for, as a guard against edits
    /// that post no notification.
    private var lineStarts: (length: Int, starts: [Int])?
    func invalidateLines() { lineStarts = nil }

    /// The 1-based line holding `loc`.
    private func lineNumber(at loc: Int, in ns: NSString) -> Int {
        if lineStarts?.length != ns.length {
            var s = [0]
            ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length), options: [.byLines, .substringNotRequired]) { _, _, r, _ in
                if NSMaxRange(r) < ns.length { s.append(NSMaxRange(r)) }
            }
            lineStarts = (ns.length, s)
        }
        let starts = lineStarts?.starts ?? [0]
        var lo = 0, hi = starts.count
        while lo < hi { let mid = (lo + hi) / 2; if starts[mid] <= loc { lo = mid + 1 } else { hi = mid } }
        return max(lo, 1)
    }

    override func draw(_ dirtyRect: NSRect) {
        drawHashMarksAndLabels(in: dirtyRect)
    }

    override func mouseDown(with event: NSEvent) {
        let y = convert(event.locationInWindow, from: nil).y
        if let hit = drawn.first(where: { y >= $0.minY && y < $0.maxY }), runLines.contains(hit.line), let onRunLine {
            onRunLine(hit.line)
        } else {
            super.mouseDown(with: event)
        }
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        drawn.removeAll()
        guard let tv = textView, let lm = tv.layoutManager, let tc = tv.textContainer else { return }
        (tv.backgroundColor).setFill()
        bounds.fill()
        let ns = tv.string as NSString
        let visible = tv.visibleRect
        let glyphRange = lm.glyphRange(forBoundingRect: visible, in: tc)
        let charRange = lm.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
        // Line number of the first visible character.
        var line = lineNumber(at: charRange.location, in: ns)
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular), .foregroundColor: NSColor(Theme.lineNumber)]
        let inset = tv.textContainerInset.height
        let relativeY = convert(NSPoint.zero, from: tv).y
        var idx = charRange.location
        let end = NSMaxRange(charRange)
        func drawLine(_ n: Int, _ rect: NSRect) {
            let y = rect.minY + inset + relativeY
            let label = "\(n)" as NSString
            let size = label.size(withAttributes: attrs)
            label.draw(at: NSPoint(x: ruleThickness - 14 - size.width, y: y + (rect.height - size.height) / 2), withAttributes: attrs)
            drawn.append((n, y, y + rect.height))
            if runLines.contains(n) {
                let mid = y + rect.height / 2
                let tri = NSBezierPath()
                tri.move(to: NSPoint(x: 7, y: mid - 4.5)); tri.line(to: NSPoint(x: 15, y: mid)); tri.line(to: NSPoint(x: 7, y: mid + 4.5)); tri.close()
                NSColor(Theme.green).setFill()
                tri.fill()
            }
            if let m = marks.first(where: { $0.lines.contains(n) }) {
                NSColor(m.status.color).withAlphaComponent(0.8).setFill()
                NSBezierPath(roundedRect: NSRect(x: ruleThickness - 6, y: y, width: 3, height: rect.height), xRadius: 1.5, yRadius: 1.5).fill()
            }
        }
        if ns.length == 0 {
            drawLine(1, NSRect(x: 0, y: 0, width: 0, height: lineHeight))
            return
        }
        while idx <= end, idx < ns.length {
            let lr = ns.lineRange(for: NSRange(location: idx, length: 0))
            let g = lm.glyphRange(forCharacterRange: NSRange(location: lr.location, length: 0), actualCharacterRange: nil)
            let rect = lm.lineFragmentRect(forGlyphAt: g.location, effectiveRange: nil)
            drawLine(line, rect)
            line += 1
            idx = NSMaxRange(lr)
            if lr.length == 0 { break }
        }
        // Trailing empty line after a final newline.
        if ns.length > 0, ns.character(at: ns.length - 1) == 10, end >= ns.length {
            let rect = lm.extraLineFragmentRect
            if rect.height > 0 { drawLine(line, rect) }
        }
    }
}
