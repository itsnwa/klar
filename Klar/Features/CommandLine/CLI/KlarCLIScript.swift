import Foundation
import JavaScriptCore

/// `klar script <file.js>`: runs JavaScript in the command's own process
/// (JavaScriptCore), with a `page` that calls Klar's methods over one
/// connection, for several steps in one go. Each call waits for Klar's
/// answer and gives back its value, or throws an `Error` with Klar's `code`
/// and `remedy`; the script is the body of an async function, so `await`
/// and `return` work (a call's value needn't be awaited, but may be).
///
/// - `page`: the session's tab (or `-t`'s): `goto`, `snapshot`, `click`,
///   `fill`, `wait`, `eval`, `screenshot`… `tabs.open(url)` gives a page of
///   another tab, `tabs.list()`, `tabs.use(page)`, `tabs.close(page)`.
/// - `klar.call(method, params)` calls any method and gives its data,
///   `klar.run("snapshot -i")` runs a command line and gives its text.
/// - `console.log` / `console.error`, `sleep(ms)`, `assert(value, message)`,
///   `args` (the arguments after the file), `file.write(path, text)`.
///
/// The script reaches nothing else: no network, no files but those it
/// writes with `file.write` or a screenshot. Text from pages may be in what
/// it prints, so when the output isn't a terminal and a page's text came
/// back, everything it printed is put between the untrusted-content
/// boundaries at the end (`--json`: `{result, logs}`).
nonisolated enum KlarCLIScript {
    static let usage = "script <file.js|-> [<arg>…] | script -e <code> [<arg>…]"

    static func run(_ arguments: [String], options: inout KlarCLI.GlobalOptions) throws -> Int32 {
        var parser = ArgumentParser(arguments)
        let inline = parser.option("-e", "--eval")
        var values = try parser.positionals()
        let source: String
        let name: String
        if let inline {
            source = inline
            name = "script"
        } else {
            guard let path = values.first else {
                throw CommandLineError.usage("Name the script to run.", remedy: "Usage: \(CommandLineProtocol.commandName) \(usage)")
            }
            values.removeFirst()
            if path == "-" {
                source = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
                name = "stdin"
            } else {
                let absolute = KlarCLI.absolutePath(path)
                guard let text = try? String(contentsOfFile: absolute, encoding: .utf8) else {
                    throw CommandLineError.usage("Couldn't read the script \(absolute).")
                }
                source = text
                name = absolute
            }
        }
        let connection = try KlarCLI.Connection.open(launching: options.launches)
        let runner = Runner(connection: connection, options: options, arguments: values)
        return runner.run(source, name: name)
    }

    /// One script's run: its context, what it printed, whether a page's
    /// text came back
    private final class Runner {
        let connection: KlarCLI.Connection
        let options: KlarCLI.GlobalOptions
        let arguments: [String]
        let context = JSContext()!
        /// Printed at the end rather than as it comes: when the output is
        /// marked, or goes to a file, or is JSON
        let collects: Bool
        var logs: [String] = []
        var sawUntrusted = false

        init(connection: KlarCLI.Connection, options: KlarCLI.GlobalOptions, arguments: [String]) {
            self.connection = connection
            self.options = options
            self.arguments = arguments
            collects = options.json || options.boundaries || options.outputFile != nil
        }

        func run(_ source: String, name: String) -> Int32 {
            install()
            var outcome: (value: Any?, error: JSValue?)?
            let settle: @convention(block) (JSValue, JSValue) -> Void = { value, error in
                outcome = (value.isUndefined ? nil : value.toObject(), error.isUndefined ? nil : error)
            }
            context.setObject(settle, forKeyedSubscript: "__klarFinish" as NSString)
            // Its own line first, so the script's lines keep their numbers
            // less one, which errors are told in
            let wrapped = "(async () => {\n" + source + "\n})().then((v) => __klarFinish(v, undefined), (e) => __klarFinish(undefined, e ?? new Error('Failed')));"
            context.evaluateScript(wrapped, withSourceURL: URL(fileURLWithPath: name))
            if let exception = context.exception {
                // It didn't compile
                outcome = (nil, exception)
                context.exception = nil
            }
            guard let outcome else {
                // Nothing is left to wait for: the script awaited a promise
                // that never settles (there are no timers)
                return finish(result: nil, error: CommandLineError(
                    "script_error", "The script waited for something that never came (a promise nothing settles)."))
            }
            if let error = outcome.error {
                return finish(result: nil, error: commandError(from: error))
            }
            return finish(result: outcome.value, error: nil)
        }

        // MARK: - The script's world

        private func install() {
            let call: @convention(block) (String, JSValue) -> Any = { [unowned self] method, params in
                self.call(method, params)
            }
            let run: @convention(block) (String) -> Any = { [unowned self] line in
                self.runLine(line)
            }
            let print: @convention(block) (String, Bool) -> Void = { [unowned self] text, isError in
                self.print(text, isError: isError)
            }
            let save: @convention(block) (String, String, String) -> Any = { [unowned self] base64, path, fallback in
                self.save(base64: base64, path: path, fallback: fallback)
            }
            let write: @convention(block) (String, String) -> Any = { [unowned self] path, text in
                self.write(text, to: path)
            }
            let sleep: @convention(block) (Double) -> Void = { milliseconds in
                guard milliseconds > 0 else { return }
                usleep(useconds_t(min(milliseconds, 600_000) * 1000))
            }
            let native: [String: Any] = ["call": call, "run": run, "print": print, "save": save, "write": write, "sleep": sleep]
            context.setObject(native, forKeyedSubscript: "__klarNative" as NSString)
            context.setObject(arguments, forKeyedSubscript: "args" as NSString)
            context.setObject(options.session, forKeyedSubscript: "__klarSession" as NSString)
            context.setObject(options.tab ?? NSNull(), forKeyedSubscript: "__klarTab" as NSString)
            context.evaluateScript(prelude)
        }

        /// A method's answer as `{data, text}`, or a thrown `Error`
        private func call(_ method: String, _ params: JSValue) -> Any {
            var parameters = params.isUndefined || params.isNull ? [:] : (params.toDictionary() as? [String: Any] ?? [:])
            parameters = parameters.filter { !($0.value is NSNull) }
            if let timeout = options.timeout, parameters["timeout"] == nil { parameters["timeout"] = timeout }
            do {
                return answer(try connection.ask(method, params: parameters, options: options))
            } catch let error as CommandLineError {
                return raise(error)
            } catch {
                return raise(CommandLineError("failed", error.localizedDescription))
            }
        }

        /// A command line, as `batch` runs one: its text
        private func runLine(_ line: String) -> Any {
            do {
                var words = try ArgumentParser.split(line)
                if words.first == CommandLineProtocol.commandName || words.first == "klar" { words.removeFirst() }
                var lineOptions = options
                try lineOptions.apply(&words)
                guard let name = words.first else { throw CommandLineError.usage("klar.run needs a command.") }
                guard KlarCLICommands.local[name] == nil else {
                    throw CommandLineError.usage("klar.run can't run `\(name)`: only commands Klar answers.")
                }
                words.removeFirst()
                let request = try KlarCLICommands.request(for: name, arguments: &words, options: &lineOptions)
                let response = try connection.ask(request.method, params: request.params, options: lineOptions)
                guard let value = answer(response) as? [String: Any] else { return NSNull() }
                return value["text"] ?? ""
            } catch let error as CommandLineError {
                return raise(error)
            } catch {
                return raise(CommandLineError("failed", error.localizedDescription))
            }
        }

        private func answer(_ response: [String: Any]) -> Any {
            if let error = CommandLineError(json: response["error"]) {
                if error.untrusted { sawUntrusted = true }
                return raise(error)
            }
            let result = response["result"] as? [String: Any] ?? [:]
            if result["untrusted"] as? Bool == true { sawUntrusted = true }
            return ["data": result["data"] ?? NSNull(), "text": result["text"] as? String ?? ""]
        }

        /// Throws `error` in the script, as an `Error` with its code and
        /// remedy
        private func raise(_ error: CommandLineError) -> Any {
            let value = JSValue(newErrorFromMessage: error.message, in: context)!
            value.setValue(error.code, forProperty: "code")
            if let remedy = error.remedy { value.setValue(remedy, forProperty: "remedy") }
            if error.untrusted { value.setValue(true, forProperty: "untrusted") }
            context.exception = value
            return NSNull()
        }

        private func print(_ text: String, isError: Bool) {
            if collects {
                logs.append(isError ? "error: " + text : text)
            } else if isError {
                KlarCLI.printStandardError(text)
            } else {
                Swift.print(text)
                fflush(stdout)
            }
        }

        private func save(base64: String, path: String, fallback: String) -> Any {
            guard let bytes = Data(base64Encoded: base64) else { return raise(CommandLineError("failed", "Klar sent no picture.")) }
            let file = path.isEmpty ? fallback : KlarCLI.absolutePath(path)
            do {
                try FileManager.default.createDirectory(at: URL(fileURLWithPath: file).deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                try bytes.write(to: URL(fileURLWithPath: file))
                return file
            } catch {
                return raise(CommandLineError("failed", "Couldn't write \(file): \(error.localizedDescription)"))
            }
        }

        private func write(_ text: String, to path: String) -> Any {
            let file = KlarCLI.absolutePath(path)
            do {
                try text.write(toFile: file, atomically: true, encoding: .utf8)
                return file
            } catch {
                return raise(CommandLineError("failed", "Couldn't write \(file): \(error.localizedDescription)"))
            }
        }

        /// A script's uncaught error as the command's
        private func commandError(from value: JSValue) -> CommandLineError {
            let message = value.forProperty("message").flatMap { $0.isUndefined ? nil : $0.toString() } ?? value.toString() ?? "Failed"
            let code = value.forProperty("code").flatMap { $0.isString ? $0.toString() : nil } ?? "script_error"
            var error = CommandLineError(code, message,
                                         remedy: value.forProperty("remedy").flatMap { $0.isString ? $0.toString() : nil })
            if let line = value.forProperty("line"), line.isNumber, code == "script_error" {
                error = CommandLineError(code, "\(message) (line \(max(line.toInt32() - 1, 1)))", remedy: error.remedy)
            }
            error.untrusted = value.forProperty("untrusted")?.toBool() == true
            return error
        }

        // MARK: - The end

        private func finish(result: Any?, error: CommandLineError?) -> Int32 {
            if options.json {
                var envelope: [String: Any] = ["success": error == nil,
                                               "data": ["result": JSONSafe.value(result), "logs": logs] as [String: Any]]
                if let error { envelope["error"] = error.json }
                if sawUntrusted { envelope["untrusted"] = true }
                let text = (try? JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys, .withoutEscapingSlashes]))
                    .map { String(decoding: $0, as: UTF8.self) } ?? "{\"success\":false}"
                emit(text)
                return error == nil ? 0 : KlarCLI.Exit.failed
            }
            var lines = logs
            if error == nil, let result, !(result is NSNull) {
                let shown = result as? String ?? JSONSafe.compact(result)
                if collects { lines.append(shown) } else { Swift.print(shown) }
            }
            if collects, !lines.isEmpty {
                var text = lines.joined(separator: "\n")
                if !options.full, options.outputFile == nil, text.count > options.maxOutput {
                    let saved = KlarCLI.saveWholeOutput(text)
                    text = String(text.prefix(options.maxOutput))
                    KlarCLI.printStandardError("[Cut at \(options.maxOutput) characters."
                                               + (saved.map { " The whole output is in \($0)." } ?? "") + "]")
                }
                emit(sawUntrusted && options.boundaries && options.outputFile == nil ? KlarCLI.markedUntrusted(text) : text)
            }
            if let error {
                KlarCLI.printError(error, json: false, boundaries: options.boundaries)
                return error.code == "usage" ? KlarCLI.Exit.usage : KlarCLI.Exit.failed
            }
            return 0
        }

        private func emit(_ text: String) {
            if let file = options.outputFile {
                let path = KlarCLI.absolutePath(file)
                do {
                    try (text + "\n").write(toFile: path, atomically: true, encoding: .utf8)
                } catch {
                    KlarCLI.printStandardError("✗ Couldn't write \(path): \(error.localizedDescription)")
                }
            } else {
                Swift.print(text)
            }
        }

        // MARK: - The API

        private var prelude: String {
            """
            (() => {
              const native = __klarNative;
              const call = (method, params) => native.call(method, params ?? {});
              const data = (method, params) => call(method, params).data;
              const text = (method, params) => call(method, params).text;
              const sel = (selector) => {
                if (selector && typeof selector === 'object' && selector.ref) return selector.ref;
                return String(selector);
              };
              const show = (value) => {
                if (typeof value === 'string') return value;
                if (value === undefined) return 'undefined';
                if (typeof value === 'function') return String(value);
                try { return JSON.stringify(value, null, 2); } catch { return String(value); }
              };
              const pictureFile = (prefix, ext) => {
                const stamp = new Date().toISOString().replace(/[-:]/g, '').replace('T', '-').slice(0, 15);
                return '\(NSTemporaryDirectory())klar/' + prefix + '-' + stamp + '.' + ext;
              };

              class Page {
                constructor(tab) { this.tab = tab ?? undefined; }
                _p(params) { const p = Object.assign({}, params); if (this.tab && p.tab === undefined) p.tab = this.tab; return p; }
                _act(method, params, options) {
                  const p = this._p(Object.assign({}, options, params));
                  if (p.changes) { delete p.changes; } else if (p.noChanges === undefined) { p.noChanges = true; }
                  return text(method, p);
                }

                goto(url, options = {}) {
                  if (this.tab) return data('page.navigate', this._p(Object.assign({ url }, options)));
                  const answer = data('tabs.open', Object.assign({ urls: [url], reuse: true }, options));
                  return Array.isArray(answer) ? answer[0] : answer;
                }
                navigate(url, options) { return this.goto(url, options); }
                info() { return data('page.info', this._p()); }
                url() { return this.info().url; }
                title() { return this.info().title; }
                snapshot(options = {}) { return text('page.snapshot', this._p(options)); }
                read(options = {}) { return text('page.read', this._p(options)); }
                text(selector, options = {}) { return text('page.text', this._p(Object.assign({ selector: selector === undefined ? undefined : sel(selector) }, options))); }
                links(pattern, options = {}) { return data('page.links', this._p(Object.assign({ pattern }, options))); }
                get(what, selector, name, options = {}) { return data('page.get', this._p(Object.assign({ what, selector: selector === undefined ? undefined : sel(selector), name }, options))); }
                is(state, selector, options = {}) { return data('page.is', this._p(Object.assign({ state, selector: sel(selector) }, options))); }
                count(selector) { return this.get('count', selector); }
                find(by, value, options = {}) { return data('page.find', this._p(Object.assign({ by, value }, options))); }

                click(selector, options = {}) { return this._act('page.click', { selector: sel(selector) }, options); }
                dblclick(selector, options = {}) { return this._act('page.click', { selector: sel(selector), count: 2 }, options); }
                hover(selector, options = {}) { return this._act('page.hover', { selector: sel(selector) }, options); }
                fill(selector, value, options = {}) { return this._act('page.fill', { selector: sel(selector), text: String(value ?? '') }, options); }
                type(selectorOrText, maybeText, options = {}) {
                  const params = maybeText === undefined ? { text: String(selectorOrText) } : { selector: sel(selectorOrText), text: String(maybeText) };
                  return this._act('page.type', params, options);
                }
                press(...keys) { return this._act('page.press', { keys: keys.flat().map(String) }); }
                select(selector, ...values) { return this._act('page.select', { selector: sel(selector), values: values.flat().map(String) }); }
                check(selector, options = {}) { return this._act('page.check', { selector: sel(selector), checked: true }, options); }
                uncheck(selector, options = {}) { return this._act('page.check', { selector: sel(selector), checked: false }, options); }
                focus(selector) { return text('page.focus', this._p({ selector: sel(selector) })); }
                scroll(direction = 'down', amount, options = {}) { return data('page.scroll', this._p(Object.assign({ direction, amount }, options))); }
                scrollIntoView(selector) { return text('page.scrollIntoView', this._p({ selector: sel(selector) })); }
                upload(selector, ...files) { return text('page.upload', this._p({ selector: selector == null ? undefined : sel(selector), files: files.flat().map(String) })); }
                download(target, options = {}) {
                  const params = /^[a-z]+:\\/\\//i.test(String(target)) ? { url: String(target) } : { selector: sel(target) };
                  return data('page.download', this._p(Object.assign(params, options)));
                }

                eval(code, ...values) {
                  const source = typeof code === 'function'
                    ? '(' + String(code) + ')(...' + JSON.stringify(values) + ')' : String(code);
                  return data('page.eval', this._p({ code: source }));
                }
                evaluate(code, ...values) { return this.eval(code, ...values); }
                wait(what, options = {}) {
                  if (typeof what === 'number') return data('page.wait', this._p(Object.assign({ ms: what }, options)));
                  if (what && typeof what === 'object') return data('page.wait', this._p(what));
                  if (what === undefined) return data('page.wait', this._p(Object.assign({ load: true }, options)));
                  return data('page.wait', this._p(Object.assign({ selector: sel(what) }, options)));
                }
                waitForText(value, options = {}) { return data('page.wait', this._p(Object.assign({ text: value }, options))); }
                waitForURL(value, options = {}) { return data('page.wait', this._p(Object.assign({ url: value }, options))); }
                waitForLoad(options = {}) { return data('page.wait', this._p(Object.assign({ load: true }, options))); }
                back(options = {}) { return data('page.back', this._p(options)); }
                forward(options = {}) { return data('page.forward', this._p(options)); }
                reload(options = {}) { return data('page.reload', this._p(options)); }
                stop() { return data('page.stop', this._p()); }

                screenshot(path, options = {}) {
                  if (path && typeof path === 'object') { options = path; path = undefined; }
                  const params = Object.assign({}, options);
                  if (params.selector !== undefined) params.selector = sel(params.selector);
                  delete params.path;
                  const answer = data('page.screenshot', this._p(params));
                  return native.save(answer.image, path ?? options.path ?? '', pictureFile('screenshot', answer.format === 'jpeg' ? 'jpg' : 'png'));
                }
                pdf(path) { return native.save(data('page.pdf', this._p()).pdf, path ?? '', pictureFile('page', 'pdf')); }
                console(options = {}) { return data('page.console', this._p(options)); }
                errors(options = {}) { return data('page.errors', this._p(options)); }
                network(options = {}) { return data('page.network', this._p(options)); }
                waitForRequest(pattern, options = {}) { return data('page.networkWait', this._p(Object.assign({ pattern }, options))); }
                dialog() { return data('dialog.info', this._p()); }
                acceptDialog(answer) { return text('dialog.accept', this._p({ text: answer })); }
                dismissDialog() { return text('dialog.dismiss', this._p()); }
                cdp(method, params = {}) { return data('cdp.send', this._p({ method, params })).result; }
                close() { return text('tabs.close', { tabs: this.tab ? [this.tab] : [] }); }
              }

              const handleOf = (answer) => (Array.isArray(answer) ? answer[0] : answer)?.handle;

              globalThis.page = new Page(__klarTab ?? undefined);
              globalThis.Page = Page;
              globalThis.tabs = {
                open(url = 'about:blank', options = {}) {
                  return new Page(handleOf(data('tabs.open', Object.assign({ urls: [url], reuse: false }, options))));
                },
                list(options = {}) { return data('tabs.list', options); },
                page(tab) { return new Page(tab); },
                use(tab) { const handle = tab instanceof Page ? tab.tab : tab; data('session.use', { tab: handle }); return new Page(handle); },
                close(...pages) { return text('tabs.close', { tabs: pages.flat().map((p) => p instanceof Page ? p.tab : p).filter(Boolean) }); },
              };
              globalThis.klar = {
                session: __klarSession,
                call: (method, params) => data(method, params),
                answer: (method, params) => call(method, params),
                run: (line) => native.run(String(line)),
              };
              globalThis.console = {
                log: (...values) => native.print(values.map(show).join(' '), false),
                info: (...values) => native.print(values.map(show).join(' '), false),
                warn: (...values) => native.print(values.map(show).join(' '), true),
                error: (...values) => native.print(values.map(show).join(' '), true),
              };
              globalThis.sleep = (milliseconds) => native.sleep(Number(milliseconds) || 0);
              globalThis.assert = (value, message) => {
                if (!value) { const error = new Error(message ?? 'Assertion failed'); error.code = 'assertion_failed'; throw error; }
              };
              globalThis.file = { write: (path, value) => native.write(String(path), show(value)) };
            })();
            """
        }
    }
}
