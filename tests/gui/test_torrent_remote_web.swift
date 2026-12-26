import AppKit
import WebKit

/// Optional offscreen check using the same synthetic HTTP server and a disposable
/// website data store. No real app, visible windows, pasteboard or user profile.
@MainActor
enum RemoteWebTests {
    static func run(_ access: RemoteAccess) async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        // An unattached WKWebView is hidden. Simulate an active tab to exercise
        // the normal fetch path while keeping the window off the desktop.
        config.userContentController.addUserScript(WKUserScript(
            source: "Object.defineProperty(document, 'hidden', { value: false })",
            injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 1180, height: 800), configuration: config)
        defer { web.stopLoading() }
        web.load(URLRequest(url: access.url))

        func evaluate(_ expression: String, arguments: [String: Any] = [:]) async -> Bool {
            await withCheckedContinuation { completed in
                web.callAsyncJavaScript(expression, arguments: arguments, in: nil, in: .page) { result in
                    switch result {
                    case .success(let value): completed.resume(returning: (value as? Bool) == true)
                    case .failure: completed.resume(returning: false)
                    }
                }
            }
        }

        func expect(_ predicate: String, _ description: String) async throws {
            for _ in 0..<100 {
                if await evaluate("return !!(" + predicate + ")") { return }
                try await Task.sleep(for: .milliseconds(80))
            }
            if await evaluate("return document.getElementById('notice')?.textContent === 'Use the address shown in Settings.'") {
                fatalError("The browser did not send the expected local origin")
            }
            if await evaluate("return document.getElementById('notice')?.classList.contains('error')") {
                fatalError("The browser reported a request error during " + description)
            }
            fatalError("Web fixture timed out waiting for " + description)
        }

        try await expect("document.readyState === 'complete' && document.getElementById('key')", "page load")
        try await expect("""
            document.title === 'Swell – Remote' && document.querySelector('.mast strong').textContent === 'Swell' &&
            document.getElementById('gate').textContent.includes('In Swell')
            """, "Swell remote title, header and connection instructions")
        let submitted = await evaluate("""
            document.getElementById('key').value = session;
            document.getElementById('unlock').requestSubmit();
            return true;
            """, arguments: ["session": access.key])
        precondition(submitted)
        try await expect("document.querySelectorAll('#rows li').length === 3", "authenticated rows")
        try await expect("document.documentElement.scrollWidth <= window.innerWidth", "desktop layout")
        web.frame.size.width = 320
        try await expect("""
            window.innerWidth === 320 && document.documentElement.scrollWidth <= 320 &&
            document.getElementById('refresh').getBoundingClientRect().width >= 44 &&
            document.getElementById('refresh').getBoundingClientRect().height >= 44
            """, "compact toolbar tap target")
        web.frame.size.width = 360
        try await expect("window.innerWidth === 360 && document.documentElement.scrollWidth <= 360", "mobile layout")
        let toolbarFits = await evaluate("""
            const search = document.getElementById('search').getBoundingClientRect();
            const state = document.getElementById('state');
            const box = state.getBoundingClientRect(), style = getComputedStyle(state);
            const ctx = document.createElement('canvas').getContext('2d');
            ctx.font = style.fontSize + ' ' + style.fontFamily;
            const label = Math.max(...Array.from(state.options, o => ctx.measureText(o.textContent).width));
            const space = state.clientWidth - parseFloat(style.paddingLeft) - parseFloat(style.paddingRight);
            return search.bottom <= box.top && label <= space && search.height >= 44 && box.height >= 44;
            """)
        precondition(toolbarFits, "Search and all status labels must fit at phone width")
        let editor = await evaluate("""
            document.getElementById('show-add').click();
            const magnet = document.getElementById('magnet'), paused = document.getElementById('paused');
            const check = paused.getBoundingClientRect(), label = paused.labels[0].getBoundingClientRect();
            return document.activeElement === magnet && paused.checked &&
                Math.abs(check.top + check.height / 2 - label.top - label.height / 2) < 2;
            """)
        precondition(editor, "Opening Add must focus the link and align Start paused")
        let invalid = await evaluate("""
            document.getElementById('magnet').value = 'invalid';
            document.getElementById('add').requestSubmit();
            return true;
            """)
        precondition(invalid)
        try await expect("""
            document.querySelector('#magnet[aria-invalid=true]') &&
            document.querySelector('#magnet-error').textContent.length > 0 &&
            !document.querySelector('#notice').classList.contains('error') &&
            document.activeElement === document.getElementById('magnet')
            """, "inline magnet validation")
        let cancelled = await evaluate("""
            const magnet = document.getElementById('magnet'), add = document.getElementById('show-add');
            magnet.dispatchEvent(new Event('input'));
            if (document.getElementById('magnet-error').textContent) return false;
            magnet.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }));
            return document.getElementById('add').hidden && !magnet.value &&
                add.getAttribute('aria-expanded') === 'false' && document.activeElement === add;
            """)
        precondition(cancelled, "Escape must dismiss the draft and restore focus")
        let filtered = await evaluate("""
            const search = document.getElementById('search');
            search.value = 'beta';
            search.dispatchEvent(new Event('input'));
            return true;
            """)
        precondition(filtered)
        try await expect("document.querySelectorAll('#rows li').length === 1 && document.querySelector('#rows b').textContent === 'Linux beta'", "search results")
        let paused = await evaluate("document.querySelector('#rows .toggle').click(); return true")
        precondition(paused)
        try await expect("document.querySelector('#notice').textContent === 'Command sent.'", "pause command")
        let cleared = await evaluate("""
            document.getElementById('lock').click();
            return document.getElementById('library').hidden &&
                !document.getElementById('key').value &&
                !document.querySelector('#rows li') &&
                !localStorage.length && !sessionStorage.length;
            """)
        precondition(cleared)
        print("PASS: offscreen WebKit unlock, desktop and mobile layouts, magnet validation, Escape, search, pause and lock")
    }
}
