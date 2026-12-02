/// The script termdown adds to every page it shows, in its own content world so the page cannot reach it. It turns
/// the pointer events the terminal reports into selections, clicks and wheel scrolls, reports the selection as a text
/// quote, and draws review marks with the CSS Custom Highlight API, which leaves the page's DOM untouched.
///
/// Text is read from the page's text nodes (skipping scripts, styles and the like) with every run of whitespace
/// collapsed to one space, and a space between blocks, so a quote survives reformatting of the file.
public enum PageScript {
  /// The message handler name the script posts to.
  public static let handler = "termdown"
  /// The content world the script runs in.
  public static let world = "termdown"

  public static var source: String { textSource + "\n" + pageSource }

  /// Runs first in every frame, in the page's own world: removes WebRTC, which would reach the network past the
  /// content rules, in case WebKit's switch for it is missing, and turns off DNS prefetching for the document.
  public static let offlineScript = #"""
    (() => {
      for (const name of ['RTCPeerConnection', 'webkitRTCPeerConnection', 'RTCDataChannel', 'RTCIceCandidate']) {
        try { delete window[name]; } catch (e) {}
        try { Object.defineProperty(window, name, { value: undefined, configurable: false, writable: false }); }
        catch (e) {}
      }
      const meta = document.createElement('meta');
      meta.httpEquiv = 'x-dns-prefetch-control';
      meta.content = 'off';
      (document.head || document.documentElement || document).appendChild(meta);
    })();
    """#

  /// The text-quote functions, apart from the DOM so they can be tested on plain strings: `quote` makes a selector
  /// from a span of the page's normalized text, and `anchor` finds a selector's passage in it again.
  public static let textSource = #"""
    var __termdownText = (() => {
      const CONTEXT = 32;

      // The selector for [start, end) of `text`, trimmed of the spaces at its ends.
      function quote(text, start, end) {
        while (start < end && text[start] === ' ') start++;
        while (end > start && text[end - 1] === ' ') end--;
        if (end <= start) return null;
        return {
          exact: text.slice(start, end),
          prefix: text.slice(Math.max(0, start - CONTEXT), start),
          suffix: text.slice(end, end + CONTEXT)
        };
      }

      function commonSuffix(a, b) {
        let n = 0;
        while (n < a.length && n < b.length && a[a.length - 1 - n] === b[b.length - 1 - n]) n++;
        return n;
      }

      function commonPrefix(a, b) {
        let n = 0;
        while (n < a.length && n < b.length && a[n] === b[n]) n++;
        return n;
      }

      // Finds a selector's passage in `text`: every place its exact text occurs, scored by how much of its prefix and
      // suffix surround it there, with a bonus inside `hint` (the span of the element its CSS path names). Null when
      // the text no longer occurs.
      function anchor(text, selector, hint) {
        const exact = selector && selector.exact;
        if (!exact) return null;
        let best = null;
        for (let at = text.indexOf(exact); at !== -1; at = text.indexOf(exact, at + 1)) {
          const end = at + exact.length;
          let score = commonSuffix(text.slice(Math.max(0, at - CONTEXT), at), selector.prefix || '')
            + commonPrefix(text.slice(end, end + CONTEXT), selector.suffix || '');
          if (hint && at >= hint.start && end <= hint.end) score += CONTEXT;
          if (!best || score > best.score) best = { start: at, end, score };
        }
        return best && { start: best.start, end: best.end };
      }

      return { quote, anchor, CONTEXT };
    })();
    """#

  static let pageSource = #"""
    (() => {
      if (window.__termdown) return;
      const SKIP = 'script,style,noscript,template,head,title,iframe,object,svg style';
      const BLOCK = /^(address|article|aside|blockquote|br|dd|details|dialog|div|dl|dt|fieldset|figcaption|figure|footer|form|h[1-6]|header|hr|li|main|nav|ol|p|pre|section|summary|table|tbody|td|tfoot|th|thead|tr|ul)$/i;
      const post = (message) => {
        try { window.webkit.messageHandlers.termdown.postMessage(message); } catch (e) {}
      };

      // MARK: Text model

      function blockOf(node) {
        let element = node.parentElement;
        while (element && !BLOCK.test(element.tagName) && element !== document.body) element = element.parentElement;
        return element;
      }

      // Whether an element shows: not display: none (no boxes) and not visibility: hidden.
      function shows(element) {
        return element.getClientRects().length > 0 && getComputedStyle(element).visibility !== 'hidden';
      }

      // The page's text with whitespace collapsed, and for each text node where its characters start and which raw
      // offset each normalized character came from. Marks anchor in all of it, hidden slides and closed details
      // included; `visibleOnly` leaves out what the page hides, for a quote of a selection that spans hidden text.
      function collect(root, visibleOnly) {
        root = root || document.body || document.documentElement;
        const pieces = [];
        let text = '';
        let lastSpace = true;
        let lastBlock = null;
        if (!root) return { text, pieces };
        const shown = new Map();
        const visible = (element) => {
          if (!visibleOnly) return true;
          if (!shown.has(element)) shown.set(element, shows(element));
          return shown.get(element);
        };
        const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT, {
          acceptNode(node) {
            const parent = node.parentElement;
            return !parent || parent.closest(SKIP) || !visible(parent)
              ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_ACCEPT;
          }
        });
        for (let node = walker.nextNode(); node; node = walker.nextNode()) {
          const raw = node.data;
          const block = blockOf(node);
          if (block !== lastBlock && !lastSpace && /\S/.test(raw)) { text += ' '; lastSpace = true; }
          if (/\S/.test(raw)) lastBlock = block;
          const index = [];
          let out = '';
          for (let i = 0; i < raw.length; i++) {
            const character = raw[i];
            if (/\s/.test(character)) {
              if (lastSpace) continue;
              out += ' ';
              lastSpace = true;
            } else {
              out += character;
              lastSpace = false;
            }
            index.push(i);
          }
          pieces.push({ node, start: text.length, index });
          text += out;
        }
        return { text, pieces };
      }

      // A normalized position as a DOM boundary. A start lands on the character at `position`, an end just after the
      // character before it, so neither strays into a block-boundary space.
      function boundary(model, position, isEnd) {
        const pieces = model.pieces;
        if (isEnd) {
          for (let i = pieces.length - 1; i >= 0; i--) {
            const piece = pieces[i];
            const k = position - 1 - piece.start;
            if (k < 0 || piece.index.length === 0) continue;
            const at = Math.min(k, piece.index.length - 1);
            return { node: piece.node, offset: piece.index[at] + 1 };
          }
        } else {
          for (const piece of pieces) {
            const k = position - piece.start;
            if (k >= piece.index.length) continue;
            return { node: piece.node, offset: piece.index[Math.max(k, 0)] };
          }
        }
        return null;
      }

      function toRange(model, start, end) {
        const from = boundary(model, start, false);
        const to = boundary(model, end, true);
        if (!from || !to) return null;
        const range = document.createRange();
        try {
          range.setStart(from.node, from.offset);
          range.setEnd(to.node, to.offset);
        } catch (e) { return null; }
        return range;
      }

      // Where a DOM range starts and ends in the normalized text.
      function offsets(model, range) {
        let start = null;
        let end = null;
        for (const piece of model.pieces) {
          if (!range.intersectsNode(piece.node)) continue;
          const count = (limit) => piece.index.filter((raw) => raw < limit).length;
          if (start === null) {
            start = piece.start + (piece.node === range.startContainer ? count(range.startOffset) : 0);
          }
          end = piece.start + (piece.node === range.endContainer ? count(range.endOffset) : piece.index.length);
        }
        if (start === null || end === null || end <= start) return null;
        return { start, end };
      }

      const { quote, anchor } = __termdownText;

      function cssPath(node) {
        let element = node && (node.nodeType === Node.ELEMENT_NODE ? node : node.parentElement);
        const parts = [];
        while (element && element.nodeType === Node.ELEMENT_NODE && element !== document.documentElement) {
          if (element === document.body) { parts.unshift('body'); break; }
          if (element.id && /^[A-Za-z][\w-]*$/.test(element.id) && document.querySelectorAll('#' + element.id).length === 1) {
            parts.unshift('#' + element.id);
            break;
          }
          const tag = element.tagName.toLowerCase();
          let index = 1;
          for (let sibling = element.previousElementSibling; sibling; sibling = sibling.previousElementSibling) {
            if (sibling.tagName === element.tagName) index++;
          }
          let same = index > 1;
          for (let sibling = element.nextElementSibling; sibling && !same; sibling = sibling.nextElementSibling) {
            if (sibling.tagName === element.tagName) same = true;
          }
          parts.unshift(same ? tag + ':nth-of-type(' + index + ')' : tag);
          element = element.parentElement;
        }
        return parts.join(' > ');
      }

      function headingBefore(node) {
        let found = null;
        for (const heading of document.querySelectorAll('h1,h2,h3,h4,h5,h6')) {
          const position = heading.compareDocumentPosition(node);
          if (heading === node || heading.contains(node) || (position & Node.DOCUMENT_POSITION_FOLLOWING)) {
            found = heading;
          } else {
            break;
          }
        }
        if (!found) return null;
        const text = found.textContent.replace(/\s+/g, ' ').trim();
        return text ? text.slice(0, 120) : null;
      }

      // The span in the normalized text of the element a CSS path names, used to prefer matches inside it.
      function hintFor(model, path) {
        if (!path) return null;
        let element = null;
        try { element = document.querySelector(path); } catch (e) {}
        if (!element) return null;
        const range = document.createRange();
        range.selectNodeContents(element);
        return offsets(model, range);
      }

      // Whether a range holds text the page hides.
      function holdsHidden(range) {
        const root = range.commonAncestorContainer;
        if (root.nodeType === Node.TEXT_NODE) return !!root.parentElement && !shows(root.parentElement);
        const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
        for (let node = walker.nextNode(); node; node = walker.nextNode()) {
          if (range.intersectsNode(node) && /\S/.test(node.data) && node.parentElement && !node.parentElement.closest(SKIP)
            && !shows(node.parentElement)) return true;
        }
        return false;
      }

      // The quote for a range: the reviewer's selection. It is quoted in the whole text, as marks anchor, unless it
      // spans text the page hides, which is then left out so a quote holds only what the reviewer saw.
      function selector(range) {
        if (!range || range.collapsed) return null;
        const model = collect(null, holdsHidden(range));
        const span = offsets(model, range);
        if (!span) return null;
        const result = quote(model.text, span.start, span.end);
        if (!result) return null;
        result.cssPath = cssPath(range.commonAncestorContainer);
        result.heading = headingBefore(range.startContainer);
        return result;
      }

      // MARK: Marks

      const colorStyle = () => {
        let style = document.getElementById('__termdown_marks');
        if (!style && document.documentElement) {
          style = document.createElement('style');
          style.id = '__termdown_marks';
          (document.head || document.documentElement).appendChild(style);
        }
        return style;
      };
      let highlightNames = [];
      let markRanges = new Map();

      function rgba(hex, alpha) {
        const match = /^#?([0-9a-f]{6})$/i.exec(hex || '');
        const value = match ? parseInt(match[1], 16) : 0x9ca3af;
        return 'rgba(' + (value >> 16) + ',' + ((value >> 8) & 255) + ',' + (value & 255) + ',' + alpha + ')';
      }

      // Anchors every mark in the page as it is now and draws them, one highlight per type. Returns the marks that
      // were not found, and whether this WebKit can draw highlights at all.
      function setMarks(marks, colors) {
        const model = collect();
        const byType = new Map();
        const unmatched = [];
        markRanges = new Map();
        // A quote of a selection that spanned hidden text left it out: such a mark is found in the visible text.
        let visibleModel = null;
        const find = (inModel, mark) => {
          const found = anchor(inModel.text, mark, hintFor(inModel, mark.cssPath));
          return found && toRange(inModel, found.start, found.end);
        };
        for (const mark of marks || []) {
          let range = find(model, mark);
          if (!range) range = find(visibleModel || (visibleModel = collect(null, true)), mark);
          if (!range) { unmatched.push(mark.seq); continue; }
          markRanges.set(mark.seq, range);
          const type = String(mark.type || 'note').toLowerCase().replace(/[^a-z0-9-]/g, '-');
          if (!byType.has(type)) byType.set(type, []);
          byType.get(type).push(range);
        }
        const supported = !!(window.CSS && CSS.highlights && window.Highlight);
        if (supported) {
          for (const name of highlightNames) CSS.highlights.delete(name);
          highlightNames = [];
          let rules = '';
          for (const [type, ranges] of byType) {
            const name = 'termdown-' + type;
            CSS.highlights.set(name, new Highlight(...ranges));
            highlightNames.push(name);
            const color = (colors || {})[type];
            rules += '::highlight(' + name + ') { background-color: ' + rgba(color, 0.32)
              + '; text-decoration: underline 2px ' + rgba(color, 0.95) + '; }\n';
          }
          const style = colorStyle();
          if (style) style.textContent = rules;
        }
        return { unmatched, supported };
      }

      // The marks whose passages overlap the reviewer's selection.
      function marksInSelection() {
        const range = own;
        if (!range || range.collapsed) return [];
        const hits = [];
        for (const [seq, mark] of markRanges) {
          if (range.compareBoundaryPoints(Range.END_TO_START, mark) < 0
            && range.compareBoundaryPoints(Range.START_TO_END, mark) > 0) hits.push(seq);
        }
        return hits;
      }

      // MARK: Scrolling

      let scroller = null;

      function scrollable(element, dx, dy) {
        if (!element || element === document.body || element === document.documentElement) return false;
        const style = getComputedStyle(element);
        const canY = dy !== 0 && /(auto|scroll|overlay)/.test(style.overflowY) && element.scrollHeight > element.clientHeight + 1;
        const canX = dx !== 0 && /(auto|scroll|overlay)/.test(style.overflowX) && element.scrollWidth > element.clientWidth + 1;
        return canY || canX;
      }

      function windowScrolls() {
        const root = document.scrollingElement || document.documentElement;
        return root.scrollHeight > innerHeight + 1 || root.scrollWidth > innerWidth + 1;
      }

      // Scrolls the innermost scrollable element under the point, else the window.
      function scrollAt(x, y, dx, dy) {
        for (let element = document.elementFromPoint(x, y); element; element = element.parentElement) {
          if (!scrollable(element, dx, dy)) continue;
          const top = element.scrollTop;
          const left = element.scrollLeft;
          element.scrollBy({ left: dx, top: dy, behavior: 'instant' });
          if (element.scrollTop !== top || element.scrollLeft !== left) { scroller = element; return metrics(); }
        }
        scroller = null;
        window.scrollBy({ left: dx, top: dy, behavior: 'instant' });
        return metrics();
      }

      // Keys scroll the window, or when it cannot scroll, the element in the middle of the page that can.
      function scrollBy(dx, dy) {
        if (scroller && scroller.isConnected) {
          scroller.scrollBy({ left: dx, top: dy, behavior: 'instant' });
          return metrics();
        }
        if (windowScrolls()) {
          window.scrollBy({ left: dx, top: dy, behavior: 'instant' });
          return metrics();
        }
        return scrollAt(innerWidth / 2, innerHeight / 2, dx, dy);
      }

      function scrollToEdge(bottom) {
        let target = scroller && scroller.isConnected ? scroller : null;
        if (!target && !windowScrolls()) {
          for (let element = document.elementFromPoint(innerWidth / 2, innerHeight / 2); element; element = element.parentElement) {
            if (scrollable(element, 0, 1)) { target = element; scroller = element; break; }
          }
        }
        if (target) target.scrollTo({ top: bottom ? target.scrollHeight : 0, behavior: 'instant' });
        else window.scrollTo({ top: bottom ? (document.scrollingElement || document.documentElement).scrollHeight : 0, behavior: 'instant' });
        return metrics();
      }

      function scrollTo(x, y) {
        window.scrollTo({ left: x, top: y, behavior: 'instant' });
        return metrics();
      }

      function metrics() {
        const element = scroller && scroller.isConnected ? scroller : (document.scrollingElement || document.documentElement);
        const isWindow = element === document.scrollingElement || element === document.documentElement;
        return {
          x: isWindow ? scrollX : element.scrollLeft,
          y: isWindow ? scrollY : element.scrollTop,
          height: element ? element.scrollHeight : 0,
          viewport: isWindow ? innerHeight : element.clientHeight,
          windowX: scrollX,
          windowY: scrollY
        };
      }

      let metricsQueued = false;
      document.addEventListener('scroll', () => {
        if (metricsQueued) return;
        metricsQueued = true;
        setTimeout(() => { metricsQueued = false; post({ kind: 'metrics', metrics: metrics() }); }, 16);
      }, { capture: true, passive: true });

      // MARK: Pointer

      let drag = null;
      // The reviewer's selection, as termdown's own pointer handling made it. The page can change the document's
      // selection whenever it likes, so only this range is quoted, copied and marked.
      let own = null;

      function keep() {
        const selection = getSelection();
        own = selection.rangeCount > 0 && !selection.isCollapsed ? selection.getRangeAt(0).cloneRange() : null;
      }

      // The reviewer's selection, shown again if the page changed it, with its quote and its text as rendered.
      function ownSelection() {
        if (!own || own.collapsed) return { selector: null, text: '' };
        const selection = getSelection();
        selection.removeAllRanges();
        selection.addRange(own.cloneRange());
        return { selector: selector(own), text: String(selection) };
      }

      function caret(x, y) {
        const range = document.caretRangeFromPoint(x, y);
        return range ? { node: range.startContainer, offset: range.startOffset } : null;
      }

      // The word around a caret in a text node, as offsets into it.
      function wordAt(at) {
        if (!at || at.node.nodeType !== Node.TEXT_NODE) return null;
        const text = at.node.data;
        const isWord = (character) => /[\p{L}\p{N}_'\u2019-]/u.test(character);
        let i = at.offset;
        if (i >= text.length || !isWord(text[i])) {
          if (i > 0 && isWord(text[i - 1])) i--;
          else return null;
        }
        let start = i;
        let end = i + 1;
        while (start > 0 && isWord(text[start - 1])) start--;
        while (end < text.length && isWord(text[end])) end++;
        return [start, end];
      }

      function fire(type, x, y, Kind) {
        const target = document.elementFromPoint(x, y);
        if (!target) return null;
        const event = new (Kind || MouseEvent)(type, {
          bubbles: true, cancelable: true, composed: true, view: window, clientX: x, clientY: y, button: 0,
          buttons: type === 'mouseup' || type === 'click' || type === 'pointerup' ? 0 : 1, pointerType: 'mouse',
          isPrimary: true
        });
        target.dispatchEvent(event);
        return target;
      }

      function down(x, y, clicks, shift) {
        const selection = getSelection();
        const at = caret(x, y);
        drag = { x, y, moved: false, clicks, anchor: at };
        if (!shift) own = null;
        fire('pointerdown', x, y, window.PointerEvent);
        fire('mousedown', x, y);
        if (!at) return;
        if (clicks >= 3) {
          // A paragraph: the whole block the press is in.
          const block = blockOf(at.node) || document.body;
          const range = document.createRange();
          range.selectNodeContents(block);
          selection.removeAllRanges();
          selection.addRange(range);
          drag.anchor = { node: range.startContainer, offset: range.startOffset };
          drag.moved = true;
          keep();
        } else if (clicks === 2) {
          const word = wordAt(at);
          if (word) {
            selection.setBaseAndExtent(at.node, word[0], at.node, word[1]);
            drag.anchor = { node: at.node, offset: word[0] };
          }
          drag.moved = true;
          keep();
        } else if (shift && own) {
          selection.removeAllRanges();
          selection.addRange(own.cloneRange());
          selection.extend(at.node, at.offset);
          drag.anchor = { node: selection.anchorNode, offset: selection.anchorOffset };
          drag.moved = true;
          keep();
        }
      }

      function move(x, y) {
        if (!drag) return;
        if (!drag.moved && Math.abs(x - drag.x) < 3 && Math.abs(y - drag.y) < 3) return;
        drag.moved = true;
        if (y < 0) window.scrollBy({ top: y, behavior: 'instant' });
        if (y > innerHeight) window.scrollBy({ top: y - innerHeight, behavior: 'instant' });
        const cx = Math.min(Math.max(x, 0), innerWidth - 1);
        const cy = Math.min(Math.max(y, 0), innerHeight - 1);
        const at = caret(cx, cy);
        if (!at || !drag.anchor) return;
        try {
          getSelection().setBaseAndExtent(drag.anchor.node, drag.anchor.offset, at.node, at.offset);
          keep();
        } catch (e) {}
      }

      // The link a release at (x, y) would click: only for a press that has not moved, so a drag is never a click.
      function clickTarget(x, y) {
        if (!drag || drag.moved || Math.abs(x - drag.x) >= 3 || Math.abs(y - drag.y) >= 3) return null;
        const target = document.elementFromPoint(x, y);
        const link = target && target.closest && target.closest('a[href], area[href]');
        return link && typeof link.href === 'string' ? link.href : null;
      }

      // Ends a press: a press that did not move is a click, which clears the selection and goes to the page.
      // The selection is read before the page hears of the release, so its handlers cannot swap it.
      function up(x, y) {
        const pressed = drag;
        drag = null;
        const click = pressed && !pressed.moved && Math.abs(x - pressed.x) < 3 && Math.abs(y - pressed.y) < 3;
        if (click) own = null;
        const selected = ownSelection();
        fire('pointerup', x, y, window.PointerEvent);
        fire('mouseup', x, y);
        if (!click) return { clicked: false, selection: selected };
        getSelection().removeAllRanges();
        const target = fire('click', x, y);
        const link = target && target.closest && target.closest('a[href]');
        if (target && target.closest && target.closest('input,textarea,select,button,[contenteditable]')) {
          try { target.focus(); } catch (e) {}
        }
        return { clicked: true, href: link ? link.href : null, selection: selected };
      }

      function wheel(x, y, dx, dy) {
        const target = document.elementFromPoint(x, y) || document.body;
        const event = new WheelEvent('wheel', {
          bubbles: true, cancelable: true, composed: true, view: window, clientX: x, clientY: y,
          deltaX: dx, deltaY: dy, deltaMode: 0
        });
        target.dispatchEvent(event);
        if (event.defaultPrevented) return metrics();
        return scrollAt(x, y, dx, dy);
      }

      function selectAll() {
        const selection = getSelection();
        selection.removeAllRanges();
        const range = document.createRange();
        range.selectNodeContents(document.body || document.documentElement);
        selection.addRange(range);
        keep();
        return ownSelection();
      }

      // MARK: Styles

      // The window is never key, so WebKit would paint the selection in its faint inactive grey. A selection colour
      // goes first in the head, where any `::selection` rule of the page's own still wins.
      function selectionStyle() {
        if (document.getElementById('__termdown_selection') || !document.head) return;
        const style = document.createElement('style');
        style.id = '__termdown_selection';
        style.textContent = '::selection { background-color: rgba(59, 130, 246, 0.35); }';
        document.head.insertBefore(style, document.head.firstChild);
      }

      function settle() {
        selectionStyle();
        post({ kind: 'metrics', metrics: metrics() });
      }
      if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', settle);
      else settle();
      addEventListener('load', settle);
      addEventListener('resize', settle);

      window.__termdown = {
        collect, quote, anchor, offsets, toRange, cssPath, selector, setMarks, marksInSelection, scrollBy, scrollAt,
        scrollToEdge, scrollTo, metrics, down, move, clickTarget, up, wheel, selectAll,
        selectionText: () => ownSelection().text,
        clearSelection: () => { own = null; getSelection().removeAllRanges(); }
      };
    })();
    """#

  /// Runs in the page's own world, so the page's listeners see `keyCode` and `which` as a real key would set them.
  /// Returns whether the page handled the key (called `preventDefault`).
  public static let keyScript = #"""
    const target = document.activeElement || document.body || document.documentElement;
    const init = { key, code, bubbles: true, cancelable: true, composed: true, shiftKey: shift };
    const down = new KeyboardEvent('keydown', init);
    for (const name of ['keyCode', 'which']) Object.defineProperty(down, name, { get: () => keyCode });
    const handled = !target.dispatchEvent(down);
    const up = new KeyboardEvent('keyup', init);
    for (const name of ['keyCode', 'which']) Object.defineProperty(up, name, { get: () => keyCode });
    target.dispatchEvent(up);
    return handled;
    """#
}
