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
        let submitted = await evaluate("""
            document.getElementById('key').value = session;
            document.getElementById('unlock').requestSubmit();
            return true;
            """, arguments: ["session": access.key])
        precondition(submitted)
        try await expect("document.querySelectorAll('#rows li').length === 3", "authenticated rows")
        try await expect("document.documentElement.scrollWidth <= window.innerWidth", "desktop layout")
        web.frame.size.width = 360
        try await expect("window.innerWidth === 360 && document.documentElement.scrollWidth <= 360", "mobile layout")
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
        print("PASS: offscreen WebKit unlock, desktop and mobile layouts, search, pause and lock")
    }
}
