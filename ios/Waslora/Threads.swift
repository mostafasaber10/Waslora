import Foundation
import WebKit

enum ThreadsLink {
    static func isPost(_ url: URL) -> Bool {
        guard url.scheme == "https", url.user == nil, url.password == nil,
              let host = url.host?.lowercased(),
              ["threads.net", "www.threads.net", "threads.com", "www.threads.com"].contains(host) else { return false }
        return url.path.range(of: #"^/(?:@[^/]+/post|post|t|share)/[a-zA-Z0-9_-]+/?$"#, options: .regularExpression) != nil
    }

    static func mediaURL(_ text: String) -> URL? {
        guard let url = URL(string: text), url.scheme == "https", url.user == nil, url.password == nil,
              let host = url.host?.lowercased(), host.hasSuffix(".fbcdn.net") || host.hasSuffix(".cdninstagram.com"),
              !host.hasPrefix("static."), !url.path.contains("/rsrc.php/"),
              !["jpg","png","jpeg","webp","m3u8","mpd"].contains(url.pathExtension.lowercased()) else { return nil }
        return url
    }

    static func embeddedVideo(_ html: String) -> URL? {
        guard let video = html.range(of: #"(?is)<video\b[^>]*>.*?</video>"#, options: .regularExpression) else { return nil }
        let markup = String(html[video])
        guard let field = markup.range(of: #"(?i)\bsrc\s*=\s*["']https://[^"']+["']"#, options: .regularExpression),
              let quote = markup[field].firstIndex(where: { $0 == "\"" || $0 == "'" }) else { return nil }
        let value = String(markup[markup.index(after: quote)..<markup.index(before: field.upperBound)])
        return mediaURL(value.replacingOccurrences(of: "&amp;", with: "&"))
    }

    static func embeddedURL(for post: URL) async throws -> URL? {
        guard isPost(post), post.path.contains("/post/"),
              var parts = URLComponents(url: post, resolvingAgainstBaseURL: false) else { return nil }
        parts.host = "www.threads.com"
        parts.query = nil
        parts.fragment = nil
        parts.path = post.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).isEmpty
            ? "/" : "/" + post.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/embed"
        guard let embed = parts.url else { return nil }
        var request = URLRequest(url: embed, timeoutInterval: 10)
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 Version/17.5 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url?.host == parts.host, http.url?.path == parts.path else { return nil }
        var data = Data()
        for try await byte in bytes {
            if data.count == 3_000_000 { return nil }
            data.append(byte)
        }
        return embeddedVideo(String(decoding: data, as: UTF8.self))
    }
}

@MainActor
final class ThreadsResolver: NSObject, WKNavigationDelegate {
    private var page: WKWebView?
    private var failed = false

    func resolve(_ url: URL) async throws -> URL {
        guard ThreadsLink.isPost(url) else { return url }
        if let direct = try? await ThreadsLink.embeddedURL(for: url) { return direct }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 800), configuration: configuration)
        view.navigationDelegate = self
        page = view
        defer { view.stopLoading(); page = nil }
        view.load(URLRequest(url: url, timeoutInterval: 20))
        var checkedEmbed = url
        for _ in 0..<42 {
            try await Task.sleep(nanoseconds: 500_000_000)
            if failed { break }
            guard let location = view.url, ThreadsLink.isPost(location) else { continue }
            if location != checkedEmbed {
                checkedEmbed = location
                if let direct = try? await ThreadsLink.embeddedURL(for: location) { return direct }
            }
            guard let matches = try? await view.evaluateJavaScript(Self.findVideo) as? [String] else { continue }
            if let first = matches.compactMap(ThreadsLink.mediaURL).first { return first }
        }
        throw WasloraError("تعذر الوصول لفيديو عام في منشور Threads. تأكد أن المنشور متاح ويحتوي على فيديو.",
                           "No public video was available in this Threads post.")
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if navigationAction.targetFrame?.isMainFrame == true {
            guard let url = navigationAction.request.url, ThreadsLink.isPost(url) else {
                failed = true
                decisionHandler(.cancel)
                return
            }
        }
        decisionHandler(.allow)
    }

    // Only use metadata attached to this post. A generic MP4 match can be a UI animation or a reply.
    static let findVideo = #"""
    (() => {
      const result = [];
      const code = location.pathname.split('/').filter(Boolean).pop();
      function video(post) {
        if (!post || typeof post !== 'object') return;
        if (Array.isArray(post.video_versions)) {
          for (const v of [...post.video_versions].sort((a,b) => b.width - a.width)) {
            if (typeof v.url === 'string') result.push(v.url);
          }
        }
        if (Array.isArray(post.carousel_media)) post.carousel_media.forEach(video);
      }
      function visit(value, depth) {
        if (!value || typeof value !== 'object' || depth > 45) return;
        if (value.code === code || value.shortcode === code) video(value);
        for (const child of Object.values(value)) visit(child, depth + 1);
      }
      for (const script of document.querySelectorAll('script[type="application/json"]')) {
        if (script.textContent.includes('video_versions') && script.textContent.includes(code)) {
          try { visit(JSON.parse(script.textContent), 0); } catch {}
        }
      }
      for (const tag of document.querySelectorAll('meta[property="og:video"],meta[property="og:video:url"],meta[property="og:video:secure_url"]')) {
        result.push(tag.content);
      }
      const main = document.querySelector('article, [role="article"]');
      if (main && [...main.querySelectorAll('a[href]')].some(a => a.pathname.split('/').filter(Boolean).pop() === code)) {
        for (const player of main.querySelectorAll('video,video source')) result.push(player.currentSrc || player.src || '');
      }
      return result;
    })()
    """#
}
