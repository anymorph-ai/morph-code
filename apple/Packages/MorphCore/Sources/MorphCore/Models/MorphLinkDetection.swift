import Foundation

/// Rules for showing a link as a link: a code block that holds nothing but one web address renders as a link card,
/// and only web addresses offer Open in Morph and Open in Browser.
public enum MorphLinkDetection {
    /// Languages a fence around a bare address carries; a fence marked as code (`bash`, `json`) stays code.
    private static let plainLanguages: Set<String> = ["", "text", "txt", "url", "uri", "link", "plaintext", "plain"]

    /// Whether the address opens in a web browser: `http` or `https` with a host.
    public static func isWebURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        return !(url.host() ?? "").isEmpty
    }

    /// The web address a fenced code block holds when it holds only that one address, else nil.
    public static func standaloneWebURL(inCodeBlock text: String, language: String?) -> URL? {
        let lang = (language ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        guard plainLanguages.contains(lang) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 4096,
              !trimmed.contains(where: { $0.isWhitespace }),
              let url = URL(string: trimmed),
              isWebURL(url) else { return nil }
        return url
    }

    /// The card's first line: the site, without `www.`, with a port when the address names one.
    public static func displayTitle(_ url: URL) -> String {
        guard var host = url.host(), !host.isEmpty else { return url.absoluteString }
        if host.lowercased().hasPrefix("www.") {
            host = String(host.dropFirst(4))
        }
        if let port = url.port {
            host += ":\(port)"
        }
        return host
    }

    /// The card's second line: the path with its query and fragment, decoded for reading (a Korean path reads as
    /// Korean), or the whole address when it has no path.
    public static func displaySubtitle(_ url: URL) -> String {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
        var tail = components.path
        if let query = components.query {
            tail += "?" + query
        }
        if let fragment = components.fragment {
            tail += "#" + fragment
        }
        if tail.isEmpty || tail == "/" {
            return url.absoluteString
        }
        return tail.hasPrefix("/") ? tail : "/" + tail
    }
}
