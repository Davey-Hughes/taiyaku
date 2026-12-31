import CoreModels
import Foundation
import JavaScriptCore
import Testing
@testable import ReaderEngine

/// Whether a change of style or size keeps the text on the screen, in a chapter that the test lays out.
@Suite(.timeLimit(.minutes(3)))
struct BookPlaceTests {
    /// The size and style of the page. Its description stands in for the stylesheet.
    struct Page: CustomStringConvertible {
        var width = 400
        var height = 800
        var font = 18
        var isPaged: Bool
        var isVertical: Bool

        var description: String {
            "{\"width\":\(width),\"height\":\(height),\"font\":\(font),\"isPaged\":\(isPaged),\"isVertical\":\(isVertical)}"
        }
    }

    static let layouts = [true, false].flatMap { isPaged in
        [true, false].map { Page(isPaged: isPaged, isVertical: $0) }
    }

    /// A chapter of short and long paragraphs in lines of equal characters, under the bridge.
    final class Chapter {
        private let context = JSContext()!
        private(set) var page: Page

        init(_ page: Page, paragraphs: [Int]) {
            self.page = page
            context.exceptionHandler = { _, exception in
                Issue.record("\(exception?.toString() ?? "") \(exception?.objectForKeyedSubscript("stack")?.toString() ?? "")")
            }
            run(BookThemeCSSGeneratorTests.makeDOMShimScript(readyState: "complete", executeRAFs: true))
            run(Self.layoutScript)
            run("setStyle('\(page)')")
            for length in paragraphs {
                run("document.body.appendChild(makeEl('p', ['x'.repeat(\(length))]))")
            }
            run(
                BookThemeCSSGenerator.makeBridgeScript(
                    viewportWidth: Double(page.width),
                    viewportHeight: Double(page.height),
                    isPaged: page.isPaged,
                    isVertical: page.isVertical
                )
            )
        }

        @discardableResult
        func run(_ script: String) -> JSValue {
            context.evaluateScript(script)
        }

        /// Lays the chapter out anew, as the reader does: the place is taken from the screen once, and
        /// kept until the reader moves.
        func apply(_ page: Page, hasMoved: Bool) {
            if hasMoved {
                run("window.__taiyakuReader.rememberPlace && window.__taiyakuReader.rememberPlace()")
            }
            self.page = page
            run(
                "window.__taiyakuReader.applyStyle('\(page)', \(page.width), \(page.height), \(page.isPaged), \(page.isVertical), true)"
            )
        }

        /// How far into the chapter the screen starts, along the way it is read.
        var offset: Double {
            get { run("readingOffset()").toDouble() }
            set { run("scrollToReadingOffset(\(newValue))") }
        }

        var length: Double { run("layout().length").toDouble() }

        /// The first character of the first whole line on the screen.
        var firstCharacter: Int { Int(run("firstCharacterOnScreen()").toInt32()) }

        func shows(_ character: Int) -> Bool { run("isOnScreen(\(character))").toBool() }

        /// The text as the page holds it: in how many pieces, and in all.
        var text: String { run("document.body.textContent").toString() }

        private static let layoutScript = """
        var style = null;
        var known = null;
        function setStyle(text) { style = JSON.parse(text); known = null; }

        // Every paragraph starts a line, and a line goes to the next page when the page is full.
        function layout() {
          var element = document.getElementById('taiyaku-reader-style');
          var text = element ? element.textContent : JSON.stringify(style);
          if (known && known.text === text) { return known; }
          var page = JSON.parse(text);
          var lineHeight = page.font * 1.5;
          var inline = page.isVertical ? page.height - 100 : page.width - 48;
          var block = page.isVertical ? page.width - 48 : page.height - 100;
          var margin = page.isVertical ? 24 : 50;
          var perLine = Math.floor(inline / (page.font / 2));
          var starts = [];
          var at = 0;
          var pageIndex = 0;
          var paragraphs = document.body.querySelectorAll('p');
          for (var i = 0; i < paragraphs.length; i++) {
            var lines = [];
            for (var n = 0; n < Math.max(1, Math.ceil(paragraphs[i].textContent.length / perLine)); n++) {
              if (page.isPaged && at + lineHeight > block) { pageIndex += 1; at = 0; }
              lines.push({ page: pageIndex, at: at + margin });
              at += lineHeight;
            }
            at += page.font;
            starts.push(lines);
          }
          known = {
            text: text, page: page, lineHeight: lineHeight, perLine: perLine, paragraphs: paragraphs, lines: starts,
            length: page.isPaged ? (pageIndex + 1) * page.width : at + 2 * margin
          };
          return known;
        }

        function viewLength() {
          var page = layout().page;
          return page.isPaged || page.isVertical ? page.width : page.height;
        }
        function readingOffset() {
          var page = layout().page;
          return page.isVertical ? -window.scrollX : (page.isPaged ? window.scrollX : window.scrollY);
        }
        function scrollToReadingOffset(value) {
          var page = layout().page;
          if (page.isVertical) { window.scrollTo(-value, 0); }
          else if (page.isPaged) { window.scrollTo(value, 0); }
          else { window.scrollTo(0, value); }
        }
        window.scrollTo = function(x, y) {
          var page = layout().page;
          var most = Math.max(0, layout().length - viewLength());
          window.scrollX = Math.round(page.isVertical ? Math.min(0, Math.max(-most, x)) : Math.max(0, Math.min(most, x)));
          window.scrollY = page.isPaged || page.isVertical ? 0 : Math.round(Math.max(0, Math.min(most, y)));
        };

        // Where a line starts, and the rectangle of one character of it.
        function lineStart(line) {
          var l = layout();
          if (!l.page.isPaged) { return line.at; }
          return line.page * l.page.width + (l.page.isVertical ? line.at : 24);
        }
        function characterRect(paragraph, index) {
          var l = layout();
          var line = l.lines[paragraph][Math.floor(index / l.perLine)];
          var along = (index % l.perLine) * l.page.font / 2;
          var left, top, width, height;
          if (l.page.isVertical) {
            width = l.lineHeight;
            height = l.page.font / 2;
            left = l.page.width - lineStart(line) - width;
            top = 50 + along;
          } else {
            width = l.page.font / 2;
            height = l.lineHeight;
            left = (l.page.isPaged ? line.page * l.page.width : 0) + 24 + along;
            top = line.at;
          }
          left -= window.scrollX;
          top -= window.scrollY;
          return { left: left, right: left + width, top: top, bottom: top + height, width: width, height: height };
        }
        function union(rects) {
          var all = {
            left: Math.min.apply(null, rects.map(function(r) { return r.left; })),
            right: Math.max.apply(null, rects.map(function(r) { return r.right; })),
            top: Math.min.apply(null, rects.map(function(r) { return r.top; })),
            bottom: Math.max.apply(null, rects.map(function(r) { return r.bottom; }))
          };
          all.width = all.right - all.left;
          all.height = all.bottom - all.top;
          return all;
        }
        function paragraphOf(node) {
          while (node && node.tagName !== 'P') { node = node.parentNode; }
          return node;
        }
        function offsetInParagraph(node) {
          var count = 0;
          var paragraph = paragraphOf(node);
          (function walk(parent) {
            for (var i = 0; i < parent.childNodes.length; i++) {
              var child = parent.childNodes[i];
              if (child === node) { return true; }
              if (child.nodeType === 3) { count += child.nodeValue.length; }
              else if (walk(child)) { return true; }
            }
            return false;
          })(paragraph);
          return count;
        }
        function rectsOf(paragraph, start, end) {
          var l = layout();
          var rects = [];
          for (var i = start; i < end; i = (Math.floor(i / l.perLine) + 1) * l.perLine) {
            var last = Math.min(end, (Math.floor(i / l.perLine) + 1) * l.perLine) - 1;
            rects.push(union([characterRect(paragraph, i), characterRect(paragraph, last)]));
          }
          return rects;
        }
        Range.prototype.getClientRects = function() {
          var offset = offsetInParagraph(this.node);
          var index = Array.prototype.indexOf.call(layout().paragraphs, paragraphOf(this.node));
          return rectsOf(index, offset + this.start, offset + this.end);
        };
        ElementNode.prototype.getClientRects = function() {
          if (!this.textContent.length) { return []; }
          var index = Array.prototype.indexOf.call(layout().paragraphs, paragraphOf(this));
          var offset = this.tagName === 'P' ? 0 : offsetInParagraph(this);
          return rectsOf(index, offset, offset + this.textContent.length);
        };
        ElementNode.prototype.getBoundingClientRect = function() {
          var rects = this.getClientRects();
          return rects.length ? union(rects) : { left: 0, right: 0, top: 0, bottom: 0, width: 0, height: 0 };
        };
        [document.documentElement, document.body].forEach(function(element) {
          Object.defineProperty(element, 'scrollWidth', { get: function() {
            var page = layout().page;
            return page.isPaged || page.isVertical ? Math.max(page.width, layout().length) : page.width;
          } });
          Object.defineProperty(element, 'scrollHeight', { get: function() {
            var page = layout().page;
            return page.isPaged || page.isVertical ? page.height : Math.max(page.height, layout().length);
          } });
        });

        function everyLine(visit) {
          var l = layout();
          var before = 0;
          for (var p = 0; p < l.lines.length; p++) {
            for (var n = 0; n < l.lines[p].length; n++) {
              var found = visit(before + n * l.perLine, lineStart(l.lines[p][n]));
              if (found !== undefined) { return found; }
            }
            before += l.paragraphs[p].textContent.length;
          }
        }
        function firstCharacterOnScreen() {
          return everyLine(function(character, start) {
            if (start >= readingOffset()) { return character; }
          });
        }
        function isOnScreen(character) {
          var start = 0;
          everyLine(function(first, at) {
            if (first > character) { return true; }
            start = at;
          });
          return start >= readingOffset() - 1 && start + (layout().page.isPaged ? 0 : layout().lineHeight) <= readingOffset() + viewLength();
        }
        """
    }

    /// Short paragraphs, and one that fills several screens.
    private static let paragraphs = Array(repeating: 30, count: 15) + [4000] + Array(repeating: 150, count: 20)

    /// Every place in the chapter that a reader can stop at: each page, or steps that cut through lines.
    private static func places(in chapter: Chapter) -> [Double] {
        let step = chapter.page.isPaged ? Double(chapter.page.width) : 137
        let last = chapter.length - Double(chapter.page.isPaged || chapter.page.isVertical ? chapter.page.width : chapter.page.height)
        return Array(stride(from: 0, through: last, by: step))
    }

    @Test("A change that moves no text leaves the place alone", arguments: layouts)
    func samePlaceWithoutReflow(page: Page) {
        let chapter = Chapter(page, paragraphs: Self.paragraphs)
        for place in Self.places(in: chapter) {
            chapter.offset = place
            chapter.apply(page, hasMoved: true)
            #expect(chapter.offset == place)
            chapter.apply(page, hasMoved: true)
            #expect(chapter.offset == place)
        }
    }

    @Test("Larger and smaller text, over and over, keeps what was on the screen and ends where it began", arguments: layouts)
    func fontThereAndBack(page: Page) {
        let chapter = Chapter(page, paragraphs: Self.paragraphs)
        for place in Self.places(in: chapter) {
            chapter.offset = place
            let first = chapter.firstCharacter
            var hasMoved = true
            for font in [19, 21, 25, 31, 25, 21, 19, 18, 14, 18, 25, 18] {
                var changed = page
                changed.font = font
                chapter.apply(changed, hasMoved: hasMoved)
                hasMoved = false
                if place > 0 {
                    #expect(chapter.shows(first), "\(font) px from \(place)")
                }
            }
            #expect(chapter.offset == place)
        }
    }

    @Test("Back on the narrower page where a place was left, the wider page is again the one it was taken from",
          arguments: layouts)
    func aPlaceLeftAndReturnedTo(page: Page) {
        let chapter = Chapter(page, paragraphs: Self.paragraphs)
        var narrow = page
        if page.isVertical { narrow.height -= 170 } else { narrow.width -= 170 }
        for place in Self.places(in: chapter) {
            chapter.offset = place
            chapter.apply(narrow, hasMoved: true)
            let left = chapter.offset
            let kept = chapter.run("window.__taiyakuReader.rememberedPlace()")
            chapter.offset = 0
            chapter.apply(narrow, hasMoved: true)
            chapter.offset = left
            chapter.run("window.__taiyakuReader.rememberPlace(undefined, \(kept.isNull ? "undefined" : kept.toString()!))")
            chapter.apply(page, hasMoved: false)
            #expect(chapter.offset == place)
            chapter.apply(page, hasMoved: true)
        }
    }

    @Test("A place left elsewhere in the chapter does not count for the page on the screen", arguments: layouts)
    func aPlaceLeftElsewhere(page: Page) {
        let chapter = Chapter(page, paragraphs: Self.paragraphs)
        let places = Self.places(in: chapter)
        chapter.offset = places[3]
        chapter.run("window.__taiyakuReader.rememberPlace()")
        let kept = chapter.run("window.__taiyakuReader.rememberedPlace()").toString() ?? ""
        chapter.offset = places[1]
        chapter.run("window.__taiyakuReader.rememberPlace(undefined, \(kept))")
        chapter.apply(page, hasMoved: false)
        #expect(chapter.offset == places[1])
    }

    @Test("Turning the screen, over and over, keeps what was on it and ends where it began", arguments: layouts)
    func rotation(page: Page) {
        let chapter = Chapter(page, paragraphs: Self.paragraphs)
        var turned = page
        (turned.width, turned.height) = (page.height, page.width)
        for place in Self.places(in: chapter) {
            chapter.offset = place
            let first = chapter.firstCharacter
            for round in 0..<3 {
                chapter.apply(turned, hasMoved: round == 0)
                if place > 0 {
                    #expect(chapter.shows(first), "turned at \(place)")
                }
                chapter.apply(page, hasMoved: false)
            }
            #expect(chapter.offset == place)
        }
    }
}
