import WebKit

/// The `klar` command's helpers in a page: run in a content world of
/// Klar's own, out of the page's scripts' reach (they share the DOM, not
/// the globals), defined once per document as `__klarCLI`.
///
/// - Snapshots list the page's landmarks, headings, text and controls as
///   an outline, each element with a ref (`e12`) that stays the same for as
///   long as the element is in the document (a WeakMap), so an agent can
///   snapshot again and see only what changed.
/// - Selectors: a ref (`@e12`), CSS, `text=…`, `role=button[name="…"]`,
///   `label=`, `placeholder=`, `testid=`, `alt=`, `title=` and XPath
///   (`xpath=…`, `//…`). Open shadow roots and same-origin frames are
///   looked into.
/// - `target` scrolls an element into view and gives the point to click,
///   in the viewport's CSS pixels, and what covers it, if anything: the
///   click itself is an NSEvent (`WebViewInput`), which the page sees as
///   the person's.
///
/// Failures are thrown as `Error("klar:<code>:<message>")`, which
/// `CommandLineMethods+Page` turns into the command's errors.
enum CommandLinePageScript {
    static let world = WKContentWorld.world(name: "klar-command-line")

    /// A function body that calls `__klarCLI[method](...args)`, defining
    /// the helpers first if this document doesn't have them yet
    static func call(_ method: String) -> String {
        "if (!globalThis.__klarCLI) {\n\(library)\n}\nreturn await globalThis.__klarCLI.\(method)(...args);"
    }

    /// `klar record`'s script, in the main frame of each document of the
    /// tab while it records (`CommandLineFlowRecorder`): it posts what the
    /// person does to `handler` as steps, each element by `selectorFor`.
    /// Clicks on controls, a field's text once it's done (a secret's
    /// left out: only its kind), a menu's choice, a checkbox's state, and
    /// Enter, Escape and arrow keys; each document's address as it loads.
    /// Only the person's own events (`isTrusted`).
    static func recorderScript(handler: String) -> String {
        "if (!globalThis.__klarCLI) {\n\(library)\n}\n" + recorder.replacingOccurrences(of: "HANDLER", with: handler)
    }

    private static let recorder = #"""
    (() => {
      if (globalThis.__klarRecording || window.top !== window) return;
      globalThis.__klarRecording = true;
      const cli = globalThis.__klarCLI;
      const post = (message) => { try { globalThis.webkit.messageHandlers.HANDLER.postMessage(message); } catch {} };
      const selectorOf = (element) => { try { return cli.selectorFor(element); } catch { return null; } };
      const fieldOf = (target) => {
        const element = target && target.nodeType === 1 ? target : target?.parentElement;
        if (!element) return null;
        if (element.isContentEditable) return element.closest('[contenteditable]:not([contenteditable="false"])') || element;
        if (element.localName === 'textarea') return element;
        if (element.localName === 'input' && !['checkbox', 'radio', 'button', 'submit', 'reset', 'image', 'file', 'range', 'color'].includes(element.type)) return element;
        return null;
      };
      const ACTIONABLE = 'a[href], button, input, select, textarea, label, summary, [role="button"], [role="link"], [role="tab"], '
        + '[role="menuitem"], [role="menuitemcheckbox"], [role="menuitemradio"], [role="option"], [role="checkbox"], [role="switch"], '
        + '[role="radio"], [role="treeitem"], [onclick], [tabindex]:not([tabindex="-1"])';

      // The field being typed in: its text is a step once it's done
      let typing = null;
      const finishTyping = () => {
        if (!typing) return;
        const { element, selector } = typing;
        typing = null;
        const secret = cli.secretKind(element);
        const value = element.isContentEditable ? element.innerText : element.value;
        post(secret ? { kind: 'step', action: 'fill', selector, secret } : { kind: 'step', action: 'fill', selector, value: String(value ?? '') });
      };

      post({ kind: 'load', url: location.href });

      addEventListener('input', (event) => {
        if (!event.isTrusted) return;
        const field = fieldOf(event.composedPath()[0]);
        if (!field) return;
        if (typing && typing.element !== field) finishTyping();
        if (!typing) {
          const selector = selectorOf(field);
          if (selector) typing = { element: field, selector };
        }
      }, true);

      addEventListener('change', (event) => {
        if (!event.isTrusted) return;
        const element = event.composedPath()[0];
        if (!element || element.nodeType !== 1) return;
        if (element.localName === 'select') {
          finishTyping();
          const selector = selectorOf(element);
          const values = Array.from(element.selectedOptions).map((option) => option.value || option.label);
          if (selector) post({ kind: 'step', action: 'select', selector, values });
        } else if (element.localName === 'input' && (element.type === 'checkbox' || element.type === 'radio')) {
          finishTyping();
          const selector = selectorOf(element);
          if (selector) post({ kind: 'step', action: 'check', selector, checked: element.checked });
        } else if (typing && typing.element === fieldOf(element)) {
          finishTyping();
        }
      }, true);

      addEventListener('click', (event) => {
        if (!event.isTrusted || event.button !== 0) return;
        const target = event.composedPath()[0];
        const start = target && target.nodeType === 1 ? target : target?.parentElement;
        if (!start) return;
        const element = start.closest(ACTIONABLE) || start;
        // Fields and menus are steps by what's typed or chosen; a click on
        // a checkbox (or its label) by its change
        if (fieldOf(element) || element.localName === 'select' || element.localName === 'option') return;
        if (element.localName === 'input' && (element.type === 'checkbox' || element.type === 'radio')) return;
        if (element.localName === 'label' && element.control && ['checkbox', 'radio'].includes(element.control.type)) return;
        finishTyping();
        const selector = selectorOf(element);
        if (selector) post({ kind: 'step', action: event.detail >= 2 ? 'dblclick' : 'click', selector });
      }, true);

      addEventListener('keydown', (event) => {
        if (!event.isTrusted || event.isComposing) return;
        const keys = ['Enter', 'Escape', 'ArrowDown', 'ArrowUp', 'Tab'];
        if (!keys.includes(event.key)) return;
        const field = fieldOf(event.composedPath()[0]);
        // Tab only moves on: what's typed is a step, the key isn't
        if (event.key === 'Tab') { finishTyping(); return; }
        if (event.key !== 'Enter' && event.key !== 'Escape' && !field) return;
        finishTyping();
        const chord = (event.metaKey ? 'Meta+' : '') + (event.ctrlKey ? 'Control+' : '') + (event.altKey ? 'Alt+' : '') + (event.shiftKey ? 'Shift+' : '') + event.key;
        post({ kind: 'step', action: 'press', key: chord, selector: field ? selectorOf(field) : null });
      }, true);

      addEventListener('pagehide', finishTyping, true);
      addEventListener('blur', (event) => { if (typing && event.composedPath()[0] === typing.element) finishTyping(); }, true);
    })();
    """#

    private static let library = #"""
    const VOID_TAGS = new Set(['script', 'style', 'noscript', 'template', 'head', 'meta', 'link', 'base', 'title']);
    const INTERACTIVE = new Set(['link', 'button', 'checkbox', 'radio', 'textbox', 'searchbox', 'combobox', 'listbox',
      'option', 'slider', 'spinbutton', 'switch', 'tab', 'menuitem', 'menuitemcheckbox', 'menuitemradio', 'treeitem',
      'gridcell', 'columnheader']);
    const NAME_FROM_CONTENT = new Set(['link', 'button', 'heading', 'option', 'tab', 'menuitem', 'menuitemcheckbox',
      'menuitemradio', 'treeitem', 'cell', 'gridcell', 'columnheader', 'rowheader', 'checkbox', 'radio', 'switch',
      'tooltip', 'legend', 'caption', 'summary', 'label']);
    const TEXT_BLOCKS = new Set(['paragraph', 'listitem', 'cell', 'blockquote', 'caption', 'term', 'definition', 'code']);
    const LANDMARKS = new Set(['banner', 'navigation', 'main', 'contentinfo', 'complementary', 'search', 'form', 'region',
      'dialog', 'alertdialog']);

    const refs = new Map();
    const elementRefs = new WeakMap();
    let nextRef = 1;

    const fail = (code, message) => { throw new Error('klar:' + code + ':' + message); };
    const clean = (text) => (text || '').replace(/\s+/g, ' ').trim();
    const clip = (text, length) => text.length > length ? text.slice(0, length - 1) + '…' : text;
    const quote = (text) => '"' + text.replace(/"/g, '\\"') + '"';

    const refOf = (element) => {
      let ref = elementRefs.get(element);
      if (!ref) {
        ref = 'e' + nextRef++;
        elementRefs.set(element, ref);
        refs.set(ref, new WeakRef(element));
      }
      return ref;
    };

    const elementOf = (ref) => {
      const entry = refs.get(ref);
      if (!entry) fail('unknown_ref', '@' + ref + " isn't from this page: it may have changed since the snapshot");
      const element = entry.deref();
      if (!element || !element.isConnected) fail('stale_ref', '@' + ref + ' is gone from the page');
      return element;
    };

    // MARK: Roles and names

    const inputRole = (input) => {
      const type = (input.getAttribute('type') || 'text').toLowerCase();
      switch (type) {
        case 'button': case 'submit': case 'reset': case 'image': return 'button';
        case 'checkbox': return input.getAttribute('switch') !== null ? 'switch' : 'checkbox';
        case 'radio': return 'radio';
        case 'range': return 'slider';
        case 'number': return 'spinbutton';
        case 'search': return input.hasAttribute('list') ? 'combobox' : 'searchbox';
        case 'hidden': return null;
        case 'file': return 'button';
        case 'color': case 'date': case 'datetime-local': case 'month': case 'time': case 'week': return 'textbox';
        default: return input.hasAttribute('list') ? 'combobox' : 'textbox';
      }
    };

    const roleOf = (element) => {
      const explicit = (element.getAttribute('role') || '').trim().split(/\s+/)[0];
      if (explicit && explicit !== 'none' && explicit !== 'presentation' && explicit !== 'generic') return explicit;
      if (explicit === 'none' || explicit === 'presentation') return null;
      const tag = element.localName;
      switch (tag) {
        case 'a': case 'area': return element.hasAttribute('href') ? 'link' : null;
        case 'button': return 'button';
        case 'input': return inputRole(element);
        case 'textarea': return 'textbox';
        case 'select': return element.multiple || element.size > 1 ? 'listbox' : 'combobox';
        case 'option': return 'option';
        case 'img': return element.getAttribute('alt') === '' ? null : 'img';
        case 'svg': return element.getAttribute('aria-label') || element.querySelector(':scope > title') ? 'img' : null;
        case 'h1': case 'h2': case 'h3': case 'h4': case 'h5': case 'h6': return 'heading';
        case 'nav': return 'navigation';
        case 'main': return 'main';
        case 'header': return element.closest('article, aside, main, nav, section') ? null : 'banner';
        case 'footer': return element.closest('article, aside, main, nav, section') ? null : 'contentinfo';
        case 'aside': return 'complementary';
        case 'search': return 'search';
        case 'form': return nameOf(element, 'form') ? 'form' : null;
        case 'section': return nameOf(element, 'region') ? 'region' : null;
        case 'article': return 'article';
        case 'ul': case 'ol': case 'menu': return 'list';
        case 'li': return 'listitem';
        case 'dl': return 'list';
        case 'dt': return 'term';
        case 'dd': return 'definition';
        case 'table': return 'table';
        case 'tr': return 'row';
        case 'td': return 'cell';
        case 'th': return element.closest('thead') || element.getAttribute('scope') === 'col' ? 'columnheader' : 'rowheader';
        case 'caption': return 'caption';
        case 'dialog': return 'dialog';
        case 'details': return 'group';
        case 'summary': return 'button';
        case 'fieldset': return 'group';
        case 'legend': return 'legend';
        case 'p': return 'paragraph';
        case 'blockquote': return 'blockquote';
        case 'pre': return 'code';
        case 'figure': return 'figure';
        case 'figcaption': return 'caption';
        case 'iframe': return 'iframe';
        case 'video': return 'video';
        case 'audio': return 'audio';
        case 'hr': return 'separator';
        case 'progress': return 'progressbar';
        case 'meter': return 'meter';
        case 'label': return 'label';
        case 'output': return 'status';
      }
      if (element.isContentEditable && !element.parentElement?.isContentEditable) return 'textbox';
      if (element.hasAttribute('onclick') || (element.tabIndex >= 0 && element.hasAttribute('tabindex'))) return 'button';
      return null;
    };

    const textOfIDs = (element, attribute) => {
      const ids = (element.getAttribute(attribute) || '').split(/\s+/).filter(Boolean);
      const root = element.getRootNode();
      return clean(ids.map((id) => (root.getElementById ? root.getElementById(id) : document.getElementById(id))?.textContent || '').join(' '));
    };

    const labelText = (element) => {
      const labels = element.labels ? Array.from(element.labels) : [];
      return clean(labels.map((label) => {
        // The label's own text, not the control's inside it
        const copy = label.cloneNode(true);
        copy.querySelectorAll('input, select, textarea, button').forEach((child) => child.remove());
        return copy.textContent;
      }).join(' '));
    };

    const contentText = (element) => {
      let text = '';
      try { text = element.innerText; } catch { text = element.textContent; }
      return clean(text || element.textContent || '');
    };

    function nameOf(element, role) {
      const labelledBy = textOfIDs(element, 'aria-labelledby');
      if (labelledBy) return labelledBy;
      const label = clean(element.getAttribute('aria-label'));
      if (label) return label;
      const tag = element.localName;
      if (tag === 'input' || tag === 'textarea' || tag === 'select') {
        const type = (element.getAttribute('type') || '').toLowerCase();
        if (['button', 'submit', 'reset'].includes(type)) return clean(element.value) || (type === 'submit' ? 'Submit' : type === 'reset' ? 'Reset' : '');
        if (type === 'image') return clean(element.alt) || 'Submit';
        const fromLabel = labelText(element);
        if (fromLabel) return fromLabel;
        const placeholder = clean(element.getAttribute('placeholder'));
        if (placeholder) return placeholder;
      }
      if (tag === 'img' || tag === 'area') {
        const alt = clean(element.getAttribute('alt'));
        if (alt) return alt;
      }
      if (tag === 'svg') {
        const title = element.querySelector(':scope > title');
        if (title) return clean(title.textContent);
      }
      if (tag === 'fieldset') {
        const legend = element.querySelector(':scope > legend');
        if (legend) return clean(legend.textContent);
      }
      if (tag === 'table') {
        const caption = element.querySelector(':scope > caption');
        if (caption) return clean(caption.textContent);
      }
      if (tag === 'iframe') return clean(element.getAttribute('title'));
      if (role && NAME_FROM_CONTENT.has(role)) {
        const text = contentText(element);
        if (text) return text;
        // An icon button: its image's description
        const image = element.querySelector('img[alt], svg[aria-label], [aria-label]');
        if (image) return clean(image.getAttribute('alt') || image.getAttribute('aria-label'));
      }
      return clean(element.getAttribute('title'));
    }

    // MARK: Visibility

    const isHidden = (element) => {
      if (element.hidden || element.getAttribute('aria-hidden') === 'true') return true;
      if (element.localName === 'input' && (element.getAttribute('type') || '').toLowerCase() === 'hidden') return true;
      if (element.checkVisibility) {
        if (!element.checkVisibility({ checkOpacity: false, checkVisibilityCSS: true })) {
          return getComputedStyle(element).display !== 'contents';
        }
        return false;
      }
      const style = getComputedStyle(element);
      return style.display === 'none' || style.visibility === 'hidden';
    };

    const isVisible = (element) => {
      if (!element.isConnected || isHidden(element)) return false;
      for (let parent = element.parentElement; parent; parent = parent.parentElement) {
        if (parent.getAttribute('aria-hidden') === 'true' || parent.hidden) return false;
      }
      const rect = element.getBoundingClientRect();
      return rect.width > 0 && rect.height > 0;
    };

    const isDisabled = (element) => {
      if (element.disabled) return true;
      if (element.getAttribute('aria-disabled') === 'true') return true;
      const fieldset = element.closest('fieldset[disabled]');
      return !!fieldset && !fieldset.querySelector(':scope > legend')?.contains(element);
    };

    // A field `klar signin` filled (`data-klar-filled`, set by the autofill
    // script) stays a secret even if the page shows it as text
    const isPasswordLike = (element) => {
      if (element.hasAttribute('data-klar-filled')) return true;
      if (element.localName !== 'input') return false;
      const type = (element.getAttribute('type') || '').toLowerCase();
      const hints = ((element.getAttribute('autocomplete') || '') + ' ' + (element.name || '') + ' ' + (element.id || '')).toLowerCase();
      return type === 'password' || /cc-number|cc-csc|cvc|cvv|one-time-code|\bpin\b|\botp\b/.test(hints);
    };

    const valueText = (element) => {
      const tag = element.localName;
      if (tag === 'select') {
        return clean(Array.from(element.selectedOptions).map((option) => option.label || option.text).join(', '));
      }
      if (tag === 'input' || tag === 'textarea') {
        const type = (element.getAttribute('type') || '').toLowerCase();
        if (['checkbox', 'radio', 'button', 'submit', 'reset', 'image', 'file'].includes(type)) {
          return type === 'file' ? Array.from(element.files || []).map((file) => file.name).join(', ') : '';
        }
        if (!element.value) return '';
        return isPasswordLike(element) ? '••••' : element.value.replace(/\s+/g, ' ');
      }
      if (element.isContentEditable) return clean(element.innerText);
      return '';
    };

    // MARK: Snapshot

    const urlText = (href) => {
      try {
        const url = new URL(href, location.href);
        if (url.origin === location.origin) return url.pathname + url.search + url.hash;
        return url.href;
      } catch { return href; }
    };

    const describeLine = (element, role, options = {}) => {
      const name = nameOf(element, role);
      const attributes = ['ref=' + refOf(element)];
      if (role === 'heading') attributes.push('level=' + (Number(element.localName.slice(1)) || Number(element.getAttribute('aria-level')) || 2));
      if (role === 'checkbox' || role === 'radio' || role === 'switch' || role === 'menuitemcheckbox' || role === 'menuitemradio') {
        const checked = element.indeterminate ? 'mixed' : (element.checked ?? element.getAttribute('aria-checked') === 'true');
        attributes.push(checked === 'mixed' ? 'checked=mixed' : checked ? 'checked' : 'unchecked');
      }
      const type = element.localName === 'input' ? (element.getAttribute('type') || '').toLowerCase() : '';
      if (type && !['text', 'checkbox', 'radio', 'button', 'submit', 'search'].includes(type)) attributes.push('type=' + type);
      if (isDisabled(element)) attributes.push('disabled');
      if (element.required || element.getAttribute('aria-required') === 'true') attributes.push('required');
      if (element.readOnly && (element.localName === 'input' || element.localName === 'textarea')) attributes.push('readonly');
      const expanded = element.getAttribute('aria-expanded') ?? (element.localName === 'details' ? String(element.open) : null);
      if (expanded !== null) attributes.push('expanded=' + expanded);
      if (element.getAttribute('aria-selected') === 'true' || (element.localName === 'option' && element.selected)) attributes.push('selected');
      const pressed = element.getAttribute('aria-pressed');
      if (pressed !== null) attributes.push('pressed=' + pressed);
      if (element.getAttribute('aria-current') && element.getAttribute('aria-current') !== 'false') attributes.push('current');
      if (element === document.activeElement) attributes.push('focused');
      if (role === 'iframe' && !frameDocument(element)) attributes.push('cross-origin');
      let line = '- ' + role + (name ? ' ' + quote(clip(name, options.nameLength || 100)) : '') + ' [' + attributes.join(', ') + ']';
      if (role === 'link' && element.getAttribute('href')) line += ' → ' + clip(urlText(element.getAttribute('href')), 120);
      const value = valueText(element);
      if (value) line += ': ' + clip(value, 200);
      return line;
    };

    const frameDocument = (frame) => {
      try { return frame.contentDocument; } catch { return null; }
    };

    const childNodesOf = (node) => {
      if (node.localName === 'slot' && node.assignedNodes) {
        const assigned = node.assignedNodes({ flatten: true });
        if (assigned.length) return assigned;
      }
      // A shadow root is what's drawn; the element's own children show
      // through its slots
      return Array.from(node.shadowRoot ? node.shadowRoot.childNodes : node.childNodes);
    };

    const modalDialog = (root) => {
      const candidates = root.querySelectorAll('dialog[open], [aria-modal="true"], [role="dialog"], [role="alertdialog"]');
      let found = null;
      for (const candidate of candidates) {
        const isModal = candidate.matches('[aria-modal="true"]') || (candidate.localName === 'dialog' && candidate.matches(':modal'));
        if (isModal && isVisible(candidate)) found = candidate;
      }
      return found;
    };

    const snapshot = (options = {}) => {
      const interactiveOnly = !!options.interactive;
      const limit = options.limit || 0;
      let root = document.body || document.documentElement;
      let note = null;
      if (options.selector) {
        root = resolve(options.selector);
      } else if (!options.all) {
        const modal = modalDialog(document);
        if (modal) {
          root = modal;
          note = 'A modal dialog is open: only it is shown (`--all` for the whole page).';
        }
      }
      const lines = [];
      let characters = 0;
      let truncated = 0;
      const push = (depth, line) => {
        if (limit && characters > limit) { truncated++; return; }
        const text = '  '.repeat(interactiveOnly ? 0 : depth) + line;
        lines.push(text);
        characters += text.length + 1;
      };

      const visit = (node, depth, inheritedText) => {
        if (node.nodeType === Node.TEXT_NODE) {
          if (interactiveOnly || inheritedText) return;
          const text = clean(node.data);
          if (text && node.parentElement && !isHidden(node.parentElement)) push(depth, '- text: ' + clip(text, 300));
          return;
        }
        if (node.nodeType !== Node.ELEMENT_NODE) {
          if (node.nodeType === Node.DOCUMENT_FRAGMENT_NODE) childNodesOf(node).forEach((child) => visit(child, depth, inheritedText));
          return;
        }
        const element = node;
        if (VOID_TAGS.has(element.localName) || isHidden(element)) return;
        const role = roleOf(element);
        if (role === 'iframe') {
          push(depth, describeLine(element, role));
          const inner = frameDocument(element);
          if (inner?.body) visit(inner.body, depth + 1, false);
          return;
        }
        if (interactiveOnly) {
          if (role && INTERACTIVE.has(role) && !(role === 'columnheader' && !element.querySelector('button, a'))) {
            push(0, describeLine(element, role, { nameLength: 80 }));
            if (role !== 'listbox' && role !== 'combobox') return;
          }
          childNodesOf(element).forEach((child) => visit(child, 0, false));
          return;
        }
        if (!role || role === 'label') {
          // A label's text is its control's name, shown on the control's line
          const quiet = inheritedText || (role === 'label' && !!element.control && isVisible(element.control));
          childNodesOf(element).forEach((child) => visit(child, depth, quiet));
          return;
        }
        if (TEXT_BLOCKS.has(role) && !element.querySelector('a[href], button, input, select, textarea, [role], [tabindex], img[alt]:not([alt=""])')) {
          const text = contentText(element);
          if (text) push(depth, '- ' + role + ' [ref=' + refOf(element) + ']: ' + clip(text, role === 'code' ? 600 : 400));
          return;
        }
        push(depth, describeLine(element, role));
        // A control's text is its name: its children aren't listed again,
        // unless there are controls among them
        if (NAME_FROM_CONTENT.has(role) && !element.querySelector('a[href], button, input, select, textarea, [role="button"], [role="link"]')) return;
        if (role === 'img' || role === 'textbox' || role === 'searchbox' || role === 'progressbar' || role === 'separator') return;
        childNodesOf(element).forEach((child) => visit(child, depth + 1, false));
      };

      visit(root, 0, false);
      if (truncated) lines.push('[' + truncated + ' more lines left out: `--full`, or `-s <selector>` to look at a part]');
      return { lines, title: document.title, url: location.href, note, truncated };
    };

    // MARK: Selectors

    const deepQueryAll = (selector, root = document) => {
      const found = [];
      const search = (scope) => {
        try { found.push(...scope.querySelectorAll(selector)); } catch (error) { fail('bad_selector', 'Not a selector: ' + selector); }
        for (const element of scope.querySelectorAll('*')) {
          if (element.shadowRoot) search(element.shadowRoot);
          if (element.localName === 'iframe') {
            const inner = frameDocument(element);
            if (inner) search(inner);
          }
        }
      };
      search(root);
      return found;
    };

    const allElements = (root = document) => {
      const found = [];
      const walk = (scope) => {
        for (const element of scope.querySelectorAll('*')) {
          found.push(element);
          if (element.shadowRoot) walk(element.shadowRoot);
          if (element.localName === 'iframe') {
            const inner = frameDocument(element);
            if (inner) walk(inner);
          }
        }
      };
      walk(root);
      return found;
    };

    const matchesText = (actual, wanted, exact) => exact ? actual === wanted : actual.toLowerCase().includes(wanted.toLowerCase());

    const parseQuoted = (value) => {
      const trimmed = value.trim();
      if (trimmed.length >= 2 && (trimmed[0] === '"' || trimmed[0] === "'") && trimmed.endsWith(trimmed[0])) {
        return { text: trimmed.slice(1, -1), exact: true };
      }
      return { text: trimmed, exact: false };
    };

    // The smallest visible elements whose own text has `text`, each the
    // control it's in when it's in one
    const byText = (text, exact) => {
      const matches = [];
      for (const element of allElements()) {
        if (VOID_TAGS.has(element.localName)) continue;
        const own = clean(Array.from(element.childNodes).filter((node) => node.nodeType === Node.TEXT_NODE).map((node) => node.data).join(' '));
        const candidate = own && matchesText(own, text, exact) ? element
          : (element.localName === 'input' && ['button', 'submit'].includes(element.type) && matchesText(clean(element.value), text, exact)) ? element : null;
        if (!candidate || !isVisible(candidate)) continue;
        const control = candidate.closest('a[href], button, [role="button"], [role="link"], [role="tab"], [role="menuitem"], [role="option"], label, summary') || candidate;
        if (!matches.includes(control)) matches.push(control);
      }
      return matches;
    };

    const byRole = (role, name, exact) => allElements().filter((element) =>
      roleOf(element) === role && isVisible(element) && (name === undefined || name === null || matchesText(nameOf(element, role), name, exact)));

    const byAttribute = (attribute, value, exact) => allElements().filter((element) =>
      element.hasAttribute(attribute) && matchesText(clean(element.getAttribute(attribute)), value, exact) && isVisible(element));

    const byLabel = (text, exact) => allElements().filter((element) => {
      if (!['input', 'select', 'textarea'].includes(element.localName) && !element.isContentEditable && !element.getAttribute('aria-label') && !element.getAttribute('aria-labelledby')) return false;
      const role = roleOf(element);
      if (!role) return false;
      const name = labelText(element) || clean(element.getAttribute('aria-label')) || textOfIDs(element, 'aria-labelledby');
      return name && matchesText(name, text, exact) && isVisible(element);
    });

    const matchAll = (selector) => {
      const trimmed = selector.trim();
      const ref = /^@?(e\d+)$/.exec(trimmed);
      if (ref) return [elementOf(ref[1])];
      const prefixed = /^(text|role|label|placeholder|testid|alt|title|xpath|css)=(.*)$/s.exec(trimmed);
      if (prefixed) {
        const [, kind, rest] = prefixed;
        if (kind === 'css') return deepQueryAll(rest);
        if (kind === 'xpath') return byXPath(rest);
        if (kind === 'role') {
          const parts = /^([a-z]+)(?:\[name=(.+)\])?$/i.exec(rest.trim());
          if (!parts) fail('bad_selector', 'role= takes a role and an optional [name="…"]: ' + rest);
          const name = parts[2] ? parseQuoted(parts[2]) : null;
          return byRole(parts[1].toLowerCase(), name?.text, name?.exact);
        }
        const { text, exact } = parseQuoted(rest);
        switch (kind) {
          case 'text': return byText(text, exact);
          case 'label': return byLabel(text, exact);
          case 'placeholder': return byAttribute('placeholder', text, exact);
          case 'testid': return deepQueryAll('[data-testid=' + JSON.stringify(text) + '], [data-test-id=' + JSON.stringify(text) + '], [data-test=' + JSON.stringify(text) + ']');
          case 'alt': return byAttribute('alt', text, exact);
          case 'title': return byAttribute('title', text, exact);
        }
      }
      if (trimmed.startsWith('//') || trimmed.startsWith('(//')) return byXPath(trimmed);
      return deepQueryAll(trimmed);
    };

    const byXPath = (expression) => {
      const found = [];
      try {
        const result = document.evaluate(expression, document, null, XPathResult.ORDERED_NODE_SNAPSHOT_TYPE, null);
        for (let index = 0; index < result.snapshotLength; index++) {
          const node = result.snapshotItem(index);
          if (node.nodeType === Node.ELEMENT_NODE) found.push(node);
        }
      } catch { fail('bad_selector', 'Not an XPath expression: ' + expression); }
      return found;
    };

    // One element: the first visible match, else the first match
    function resolve(selector, nth) {
      const matches = matchAll(selector);
      if (!matches.length) fail('no_match', 'Nothing on the page matches ' + selector);
      if (nth !== undefined && nth !== null) {
        const index = nth < 0 ? matches.length + nth : nth;
        if (!matches[index]) fail('no_match', selector + ' matches ' + matches.length + ' element' + (matches.length === 1 ? '' : 's') + ', not ' + (nth + 1));
        return matches[index];
      }
      return matches.find(isVisible) || matches[0];
    }

    // MARK: Acting

    // The element's frame's offset in the top document's viewport
    const frameOffset = (element) => {
      let x = 0, y = 0;
      let view = element.ownerDocument.defaultView;
      while (view && view !== window && view.frameElement) {
        const frame = view.frameElement;
        const rect = frame.getBoundingClientRect();
        x += rect.left + frame.clientLeft;
        y += rect.top + frame.clientTop;
        view = frame.ownerDocument.defaultView;
      }
      return { x, y };
    };

    const describe = (element) => {
      const role = roleOf(element);
      const name = nameOf(element, role);
      return (role || element.localName) + (name ? ' ' + quote(clip(name, 60)) : '') + ' [ref=' + refOf(element) + ']';
    };

    const deepElementFromPoint = (x, y) => {
      let element = document.elementFromPoint(x, y);
      let offsetX = 0, offsetY = 0;
      for (let depth = 0; element && depth < 8; depth++) {
        if (element.shadowRoot) {
          const inner = element.shadowRoot.elementFromPoint(x - offsetX, y - offsetY);
          if (inner && inner !== element) { element = inner; continue; }
        }
        if (element.localName === 'iframe') {
          const inner = frameDocument(element);
          if (inner) {
            const rect = element.getBoundingClientRect();
            offsetX += rect.left + element.clientLeft;
            offsetY += rect.top + element.clientTop;
            const hit = inner.elementFromPoint(x - offsetX, y - offsetY);
            if (hit) { element = hit; continue; }
          }
        }
        break;
      }
      return element;
    };

    const contains = (outer, inner) => {
      for (let node = inner; node; node = node.parentNode || node.host) {
        if (node === outer) return true;
      }
      return false;
    };

    const target = (selector, options = {}) => {
      const element = resolve(selector, options.nth);
      if (!isVisible(element)) fail('not_visible', describe(element) + " isn't visible");
      if (!options.allowDisabled && isDisabled(element)) fail('disabled', describe(element) + ' is disabled');
      let rect = element.getClientRects()[0] || element.getBoundingClientRect();
      let offset = frameOffset(element);
      const inView = (r) => r.top + offset.y >= 0 && r.left + offset.x >= 0
        && r.bottom + offset.y <= window.innerHeight && r.right + offset.x <= window.innerWidth;
      if (!inView(rect)) {
        element.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
        rect = element.getClientRects()[0] || element.getBoundingClientRect();
        offset = frameOffset(element);
      }
      const x = Math.min(Math.max(rect.left + rect.width / 2 + offset.x, 1), window.innerWidth - 1);
      const y = Math.min(Math.max(rect.top + rect.height / 2 + offset.y, 1), window.innerHeight - 1);
      const hit = deepElementFromPoint(x, y);
      let covered = null;
      if (hit && !contains(element, hit) && !contains(hit, element)) {
        const label = hit.closest && hit.closest('label');
        const isOwnLabel = label && (label.control === element || contains(label, element));
        if (!isOwnLabel) covered = describe(hit);
      }
      return { x, y, width: rect.width, height: rect.height, covered, describe: describe(element), ref: refOf(element) };
    };

    const selectAllIn = (element) => {
      if (element.localName === 'input' || element.localName === 'textarea') {
        try { element.select(); return; } catch {}
        try { element.setSelectionRange(0, element.value.length); return; } catch {}
      }
      const selection = element.ownerDocument.getSelection();
      const range = element.ownerDocument.createRange();
      range.selectNodeContents(element);
      selection.removeAllRanges();
      selection.addRange(range);
    };

    const caretToEnd = (element) => {
      if (element.localName === 'input' || element.localName === 'textarea') {
        try { const end = element.value.length; element.setSelectionRange(end, end); } catch {}
        return;
      }
      const selection = element.ownerDocument.getSelection();
      const range = element.ownerDocument.createRange();
      range.selectNodeContents(element);
      range.collapse(false);
      selection.removeAllRanges();
      selection.addRange(range);
    };

    const SET_BY_VALUE = new Set(['date', 'datetime-local', 'month', 'time', 'week', 'color', 'range']);

    const setNativeValue = (element, value) => {
      const prototype = Object.getPrototypeOf(element);
      const setter = Object.getOwnPropertyDescriptor(prototype, 'value')?.set;
      if (setter) setter.call(element, value); else element.value = value;
      element.dispatchEvent(new Event('input', { bubbles: true }));
      element.dispatchEvent(new Event('change', { bubbles: true }));
    };

    // Focuses a field to type into: everything in it selected (`replace`),
    // else the caret at its end. A field typing can't fill (a date, a
    // color) gets `value` set directly.
    const prepareTyping = (selector, options = {}) => {
      const element = resolve(selector, options.nth);
      const tag = element.localName;
      const type = tag === 'input' ? (element.getAttribute('type') || 'text').toLowerCase() : '';
      if (tag === 'select') fail('use_select', describe(element) + ' is a menu: use `klar select`');
      if (['checkbox', 'radio'].includes(type)) fail('use_check', describe(element) + ' is a ' + type + ': use `klar check` or `klar uncheck`');
      if (type === 'file') fail('use_upload', describe(element) + ' takes files, not text');
      if (['button', 'submit', 'reset', 'image'].includes(type)) fail('not_editable', describe(element) + ' is a button');
      const editable = tag === 'input' || tag === 'textarea' || element.isContentEditable;
      if (!editable) fail('not_editable', describe(element) + " isn't a field");
      if (isDisabled(element)) fail('disabled', describe(element) + ' is disabled');
      if (element.readOnly) fail('readonly', describe(element) + ' is read-only');
      if (!isVisible(element)) fail('not_visible', describe(element) + " isn't visible");
      element.scrollIntoView({ block: 'center', inline: 'nearest', behavior: 'instant' });
      if (SET_BY_VALUE.has(type) && options.value !== undefined) {
        element.focus();
        setNativeValue(element, options.value);
        return { done: true, describe: describe(element), value: valueText(element) };
      }
      element.focus();
      if (options.replace) selectAllIn(element); else caretToEnd(element);
      const active = element.getRootNode().activeElement || document.activeElement;
      return { done: false, describe: describe(element), focused: active === element || contains(element, active) };
    };

    const focusedField = () => {
      let element = document.activeElement;
      while (element?.shadowRoot?.activeElement) element = element.shadowRoot.activeElement;
      while (element?.localName === 'iframe') {
        const inner = frameDocument(element);
        if (!inner?.activeElement) break;
        element = inner.activeElement;
      }
      return element && element !== document.body ? describe(element) : null;
    };

    // Sets a field's value as a script would, with input and change
    // events: when typing didn't reach it
    const setValue = (selector, value, nth) => {
      const element = resolve(selector, nth);
      if (element.localName === 'input' || element.localName === 'textarea') {
        element.focus();
        setNativeValue(element, value);
      } else if (element.isContentEditable) {
        element.focus();
        element.textContent = value;
        element.dispatchEvent(new InputEvent('input', { bubbles: true, inputType: 'insertText', data: value }));
      } else {
        fail('not_editable', describe(element) + " isn't a field");
      }
      return valueText(element);
    };

    const fieldValueIs = (selector, expected, nth) => {
      const element = resolve(selector, nth);
      if (element.localName === 'input' || element.localName === 'textarea') return element.value === expected;
      if (element.isContentEditable) return clean(element.innerText) === clean(expected);
      return false;
    };

    const valueOf = (selector, nth) => {
      const element = resolve(selector, nth);
      return { value: valueText(element), describe: describe(element) };
    };

    const selectOptions = (selector, values, options = {}) => {
      const element = resolve(selector, options.nth);
      if (element.localName !== 'select') {
        // A custom menu: open it, and the agent picks the option next
        fail('not_select', describe(element) + " isn't a menu (<select>): click it, then click the option");
      }
      if (isDisabled(element)) fail('disabled', describe(element) + ' is disabled');
      const all = Array.from(element.options);
      const chosen = [];
      for (const wanted of values) {
        const option = options.byIndex
          ? all[Number(wanted)]
          : all.find((o) => o.value === wanted) || all.find((o) => clean(o.label || o.text) === wanted)
            || all.find((o) => clean(o.label || o.text).toLowerCase().includes(String(wanted).toLowerCase()));
        if (!option) fail('no_option', describe(element) + ' has no option ' + JSON.stringify(wanted) + '. Options: ' + all.map((o) => JSON.stringify(clean(o.label || o.text))).slice(0, 30).join(', '));
        chosen.push(option);
      }
      if (!element.multiple && chosen.length > 1) fail('usage', describe(element) + ' takes one option');
      element.focus();
      for (const option of all) {
        const selected = chosen.includes(option);
        if (option.selected !== selected) option.selected = selected;
      }
      element.dispatchEvent(new Event('input', { bubbles: true }));
      element.dispatchEvent(new Event('change', { bubbles: true }));
      return { describe: describe(element), selected: chosen.map((o) => clean(o.label || o.text)) };
    };

    const checkState = (selector, nth) => {
      const element = resolve(selector, nth);
      const checked = element.indeterminate ? 'mixed'
        : 'checked' in element && (element.type === 'checkbox' || element.type === 'radio') ? element.checked
        : element.getAttribute('aria-checked') === 'true' || element.getAttribute('aria-pressed') === 'true'
          || element.getAttribute('aria-selected') === 'true';
      return { checked, describe: describe(element) };
    };

    const clickElement = (selector, nth) => {
      const element = resolve(selector, nth);
      element.click();
      return describe(element);
    };

    const focusElement = (selector, nth) => {
      const element = resolve(selector, nth);
      element.focus();
      return describe(element);
    };

    const scrollIntoView = (selector, nth) => {
      const element = resolve(selector, nth);
      element.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
      return describe(element);
    };

    const scrollPage = (options = {}) => {
      const element = options.selector ? resolve(options.selector) : null;
      const scroller = element || document.scrollingElement || document.documentElement;
      const viewport = element ? element.clientHeight : window.innerHeight;
      const width = element ? element.clientWidth : window.innerWidth;
      const amount = options.amount || Math.round((options.direction === 'left' || options.direction === 'right' ? width : viewport) * 0.8);
      const by = { top: 0, left: 0, behavior: 'instant' };
      switch (options.direction || 'down') {
        case 'down': by.top = amount; break;
        case 'up': by.top = -amount; break;
        case 'right': by.left = amount; break;
        case 'left': by.left = -amount; break;
        case 'top': scroller.scrollTo({ top: 0, behavior: 'instant' }); break;
        case 'bottom': scroller.scrollTo({ top: scroller.scrollHeight, behavior: 'instant' }); break;
        default: fail('usage', 'Scroll up, down, left, right, top or bottom');
      }
      if (by.top || by.left) (element || window).scrollBy(by);
      const top = element ? element.scrollTop : window.scrollY;
      const height = element ? element.scrollHeight : document.documentElement.scrollHeight;
      return { top: Math.round(top), height: Math.round(height), viewport: Math.round(viewport),
               atTop: top <= 0, atBottom: top + viewport >= height - 2 };
    };

    // MARK: Reading

    const get = (what, selector, name, nth) => {
      switch (what) {
        case 'title': return document.title;
        case 'url': return location.href;
        case 'count': return selector ? matchAll(selector).length : 0;
      }
      if (!selector) fail('usage', 'Name an element: get ' + what + ' <selector>');
      const element = resolve(selector, nth);
      switch (what) {
        case 'text': return contentText(element);
        case 'html': return element.outerHTML.length > 200000 ? element.outerHTML.slice(0, 200000) + '…' : element.outerHTML;
        case 'value': return valueText(element);
        case 'attr': case 'attribute':
          if (!name) fail('usage', 'Name the attribute: get attr <selector> <name>');
          return element.getAttribute(name);
        case 'box': {
          const rect = element.getBoundingClientRect();
          const offset = frameOffset(element);
          return { x: rect.left + offset.x, y: rect.top + offset.y, width: rect.width, height: rect.height };
        }
        case 'role': return roleOf(element);
        case 'name': return nameOf(element, roleOf(element));
        case 'describe': return describe(element);
        case 'styles': {
          const style = getComputedStyle(element);
          const names = name ? name.split(',').map((n) => n.trim()) : ['display', 'visibility', 'opacity', 'color', 'background-color', 'font-size', 'font-weight', 'position', 'z-index', 'cursor'];
          return Object.fromEntries(names.map((n) => [n, style.getPropertyValue(n)]));
        }
      }
      fail('usage', 'get takes title, url, count, text, html, value, attr, box, role, name, describe or styles');
    };

    const is = (state, selector, nth) => {
      const matches = matchAll(selector);
      if (state === 'present' || state === 'attached') return matches.length > 0;
      if (!matches.length) {
        if (state === 'hidden') return true;
        fail('no_match', 'Nothing on the page matches ' + selector);
      }
      const element = nth !== undefined && nth !== null ? matches[nth] : (matches.find(isVisible) || matches[0]);
      if (!element) fail('no_match', selector + ' has no match ' + (nth + 1));
      switch (state) {
        case 'visible': return isVisible(element);
        case 'hidden': return !isVisible(element);
        case 'enabled': return !isDisabled(element);
        case 'disabled': return isDisabled(element);
        case 'checked': return checkState(selector, nth).checked === true;
        case 'unchecked': return checkState(selector, nth).checked === false;
        case 'editable': return !isDisabled(element) && !element.readOnly && (['input', 'textarea'].includes(element.localName) || element.isContentEditable);
        case 'focused': return element === document.activeElement || contains(element, document.activeElement);
        case 'inviewport': {
          const rect = element.getBoundingClientRect();
          const offset = frameOffset(element);
          return rect.bottom + offset.y > 0 && rect.top + offset.y < window.innerHeight && rect.right + offset.x > 0 && rect.left + offset.x < window.innerWidth;
        }
      }
      fail('usage', 'is takes visible, hidden, enabled, disabled, checked, unchecked, editable, focused, inviewport or present');
    };

    const find = (kind, value, options = {}) => {
      const exact = !!options.exact;
      let matches;
      switch (kind) {
        case 'role': matches = byRole(value.toLowerCase(), options.name ?? null, exact); break;
        case 'text': matches = byText(value, exact); break;
        case 'label': matches = byLabel(value, exact); break;
        case 'placeholder': matches = byAttribute('placeholder', value, exact); break;
        case 'alt': matches = byAttribute('alt', value, exact); break;
        case 'title': matches = byAttribute('title', value, exact); break;
        case 'testid': matches = matchAll('testid=' + value); break;
        case 'css': matches = deepQueryAll(value); break;
        default: fail('usage', 'find takes role, text, label, placeholder, alt, title, testid or css');
      }
      return matches.slice(0, options.limit || 50).map((element) => {
        const role = roleOf(element) || element.localName;
        return { ref: refOf(element), line: describeLine(element, role, { nameLength: 80 }), visible: isVisible(element) };
      }).concat(matches.length > (options.limit || 50) ? [{ more: matches.length - (options.limit || 50) }] : []);
    };

    const text = (selector, limit) => {
      const root = selector ? resolve(selector) : document.body;
      const value = root ? contentText(root) : '';
      return value.length > limit ? value.slice(0, limit) : value;
    };

    const links = (pattern, limit) => {
      let matcher = null;
      if (pattern) {
        try { matcher = new RegExp(pattern, 'i'); } catch { matcher = null; }
      }
      const seen = new Set();
      const found = [];
      for (const anchor of deepQueryAll('a[href]')) {
        const href = anchor.href;
        if (!/^https?:/i.test(href) || !isVisible(anchor)) continue;
        const name = nameOf(anchor, 'link');
        if (pattern && !(matcher ? matcher.test(href) || matcher.test(name) : (href + ' ' + name).toLowerCase().includes(pattern.toLowerCase()))) continue;
        const key = href + '\n' + name;
        if (seen.has(key)) continue;
        seen.add(key);
        found.push({ ref: refOf(anchor), text: clip(name, 120), url: href });
        if (found.length >= limit) break;
      }
      return found;
    };

    const exists = (selector, state) => {
      const matches = matchAll(selector);
      const visible = matches.some(isVisible);
      switch (state) {
        case 'attached': return matches.length > 0;
        case 'detached': return matches.length === 0;
        case 'hidden': return !visible;
        default: return visible;
      }
    };

    const hasText = (wanted) => contentText(document.body || document.documentElement).toLowerCase().includes(wanted.toLowerCase());

    const elementAt = (x, y) => {
      const element = deepElementFromPoint(x, y);
      return element ? describe(element) : null;
    };

    const pageInfo = () => ({ title: document.title, url: location.href, readyState: document.readyState });

    // A file field, or the control that opens a file chooser (`klar upload`)
    const fileInput = (selector, nth) => {
      const element = resolve(selector, nth);
      const isFile = element.localName === 'input' && (element.getAttribute('type') || '').toLowerCase() === 'file';
      return {
        isFile, describe: describe(element),
        multiple: isFile && element.multiple,
        directories: isFile && !!element.webkitdirectory,
        accept: isFile ? element.accept : '',
        disabled: !!element.disabled,
      };
    };

    // The names of the files a file field holds
    const fileNames = (selector, nth) => {
      const element = resolve(selector, nth);
      return element.files ? Array.from(element.files).map((file) => file.name) : null;
    };

    // MARK: Recording

    // An ID a framework made up for the element (React's :r1:, ember123,
    // long hashes), which won't be the same next time
    const isGeneratedID = (id) => !id || id.length > 40 || /\d{3,}|[0-9a-f]{8,}|^(ember|react|ng-|mui|radix|headlessui|:r)|:/i.test(id);

    const isUnique = (selector, element) => {
      try {
        const matches = matchAll(selector);
        return matches.length === 1 && matches[0] === element;
      } catch { return false; }
    };

    // A path of tags from the nearest ancestor with a lasting ID, as short
    // as it can be while it finds only the element
    const cssPath = (element) => {
      const parts = [];
      for (let node = element; node && node.nodeType === 1 && node !== document.documentElement; node = node.parentElement) {
        if (node !== element && node.id && !isGeneratedID(node.id)) {
          parts.unshift('#' + CSS.escape(node.id));
          break;
        }
        let part = node.localName;
        const parent = node.parentElement;
        if (parent) {
          const same = Array.from(parent.children).filter((child) => child.localName === node.localName);
          if (same.length > 1) part += ':nth-of-type(' + (same.indexOf(node) + 1) + ')';
        }
        parts.unshift(part);
        if (isUnique(parts.join(' > '), element)) break;
      }
      return parts.join(' > ');
    };

    // A selector for the element that finds it again on a later visit,
    // when its refs and the page's generated classes have changed: a test
    // ID, a lasting ID, its role and name, its label or placeholder, its
    // name, its text, else a path of tags; the first that finds only it
    const selectorFor = (element) => {
      const candidates = [];
      for (const attribute of ['data-testid', 'data-test-id', 'data-test']) {
        const value = element.getAttribute(attribute);
        if (value) candidates.push('testid=' + quote(value));
      }
      if (element.id && !isGeneratedID(element.id)) candidates.push('#' + CSS.escape(element.id));
      const role = roleOf(element);
      const name = role ? clean(nameOf(element, role)) : '';
      if (role && name && name.length <= 80 && !name.includes('"')) candidates.push('role=' + role + '[name=' + quote(name) + ']');
      const isField = ['input', 'select', 'textarea'].includes(element.localName) || element.isContentEditable;
      if (isField) {
        const label = clean(labelText(element));
        if (label && label.length <= 80 && !label.includes('"')) candidates.push('label=' + quote(label));
        const placeholder = clean(element.getAttribute('placeholder') || '');
        if (placeholder && !placeholder.includes('"')) candidates.push('placeholder=' + quote(placeholder));
        if (element.getAttribute('name')) candidates.push(element.localName + '[name=' + JSON.stringify(element.getAttribute('name')) + ']');
      } else {
        const own = clean(element.innerText || element.textContent || '');
        if (own && own.length <= 60 && !own.includes('"')) candidates.push('text=' + quote(own));
        for (const attribute of ['aria-label', 'title', 'alt']) {
          const value = element.getAttribute(attribute);
          if (value && !value.includes('"')) candidates.push(element.localName + '[' + attribute + '=' + JSON.stringify(value) + ']');
        }
        const href = element.getAttribute('href');
        if (element.localName === 'a' && href && !href.startsWith('javascript:') && href.length <= 200) candidates.push('a[href=' + JSON.stringify(href) + ']');
      }
      for (const candidate of candidates) if (isUnique(candidate, element)) return candidate;
      return cssPath(element);
    };

    // What a field's value is, if it's a secret: a password, a one-time
    // code, a card's number or code
    const secretKind = (element) => {
      if (!isPasswordLike(element)) return null;
      if (element.getAttribute('data-klar-filled') === 'code') return 'code';
      const hints = ((element.getAttribute('autocomplete') || '') + ' ' + (element.name || '') + ' ' + (element.id || '')).toLowerCase();
      if (/one-time-code|\botp\b/.test(hints)) return 'code';
      if (/cc-number/.test(hints)) return 'card';
      if (/cc-csc|cvc|cvv/.test(hints)) return 'cvc';
      if (/\bpin\b/.test(hints)) return 'pin';
      return 'password';
    };

    // How many fields `klar signin` filled with a password or code still
    // hold one: while any do, commands that could read it wait
    const filledSecrets = () => deepQueryAll('[data-klar-filled]').filter((element) => element.isConnected && element.value).length;

    globalThis.__klarCLI = {
      snapshot, target, prepareTyping, focusedField, setValue, fieldValueIs, valueOf, selectOptions, checkState, clickElement, focusElement,
      scrollIntoView, scrollPage, get, is, find, text, links, exists, hasText, elementAt, pageInfo, fileInput, fileNames,
      selectorFor, secretKind, filledSecrets,
    };
    """#
}
