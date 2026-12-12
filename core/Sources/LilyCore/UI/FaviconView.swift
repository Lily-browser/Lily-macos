import SwiftUI

/// Site icons, without telling sites what's in your history. Only a page that's open in a tab may
/// fetch its icon (you're on that site already); everywhere else (History, suggestions, sleeping
/// and restored tabs) shows the icon Lily kept from your last visit, or a globe, and never asks
/// the network. A request for `/favicon.ico` would tell the site, your network and its DNS that
/// it's in your history every time a list was drawn, and every restored tab's site at each launch.
///
/// Kept icons are small (at most 32 px), one per site, encrypted at rest like history
/// (`favicons.sealed`), at most `maxSites`, forgotten with history and by Clear Browsing Data.
/// Icons seen in private windows are shown there but never kept.
@MainActor
final class FaviconLoader {
    static let shared = FaviconLoader()
    static let maxSites = 600
    static let maxIconBytes = 16_000

    private struct Kept: Codable {
        var png: Data
        var seen: Date
    }

    /// Icons fetched this session, private windows' included (memory only).
    private let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 400
        return cache
    }()
    private var kept: [String: Kept] = [:]
    /// Icon addresses already asked for this session, each once (a failed one isn't asked again). Per address, not
    /// per site: a page's declared icon replaces the `/favicon.ico` guess asked for before the page reported it.
    private var fetched: Set<URL> = []
    /// This session's icons by address, so pages of one site with different icons (Docs, Sheets) each show theirs.
    private let byAddress: NSCache<NSURL, NSImage> = {
        let cache = NSCache<NSURL, NSImage>()
        cache.countLimit = 400
        return cache
    }()
    private var inFlight: [URL: Task<NSImage?, Never>] = [:]
    private var file: SealedFile?
    private var saveTask: Task<Void, Never>?
    private let session: URLSession

    /// The shared loader's session: no cookies, cache or credentials. Tests pass their own.
    static var ephemeral: URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 20 // idle time alone never ends a slow trickle
        return config
    }

    init(configuration: URLSessionConfiguration = FaviconLoader.ephemeral) {
        session = URLSession(configuration: configuration)
    }

    /// `directory: nil` keeps icons in memory only (the self-test).
    func load(directory: URL?, keys: KeyStore = KeychainKeyStore()) async {
        file = directory.map { SealedFile(url: $0.appendingPathComponent("favicons.sealed"), keyName: "favicons", purpose: "dev.lily.favicons.v1", keys: keys) }
        guard let file else { return }
        do {
            if let data = try await file.read() { kept = try JSONDecoder().decode([String: Kept].self, from: data) }
        } catch {
            Log.app.error("Kept site icons failed authentication; starting empty")
            kept = [:]
        }
    }

    static func site(_ page: URL?) -> String? {
        guard let page, let scheme = page.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return nil }
        return page.host?.lowercased()
    }

    /// The icon for `page`'s site from this session or a past visit; never touches the network.
    func icon(forPage page: URL?) -> NSImage? {
        guard let site = Self.site(page) else { return nil }
        if let image = cache.object(forKey: site as NSString) { return image }
        guard let entry = kept[site], let image = NSImage(data: entry.png) else { return nil }
        cache.setObject(image, forKey: site as NSString)
        return image
    }

    /// This session's icon for that exact address, if it was fetched.
    func cached(_ icon: URL) -> NSImage? { byAddress.object(forKey: icon as NSURL) }

    /// Fetches `icon` for an open page on `page`'s site; `remember: false` (private windows) shows
    /// it without keeping it.
    func fetch(_ icon: URL, forPage page: URL?, remember: Bool) async -> NSImage? {
        guard let site = Self.site(page) else { return nil }
        if let image = byAddress.object(forKey: icon as NSURL) { return image }
        // Another tab is already fetching it: wait for that answer instead of giving up.
        if let task = inFlight[icon] { return await task.value }
        guard !fetched.contains(icon) else { return nil }
        if fetched.count > 4_000 { fetched.removeAll() }
        fetched.insert(icon)
        let task = Task<NSImage?, Never> { [session] in
            guard Sanitize.isFetchableFavicon(icon), await Self.resolvesToPublic(icon),
                  let data = await Self.body(of: icon, with: session),
                  let image = NSImage(data: data), image.size.width > 0, image.size.height > 0 else { return nil }
            return image
        }
        inFlight[icon] = task
        let image = await task.value
        inFlight[icon] = nil
        guard let image else { return nil }
        byAddress.setObject(image, forKey: icon as NSURL)
        cache.setObject(image, forKey: site as NSString)
        if remember, let png = Self.smallPNG(image), png.count <= Self.maxIconBytes {
            kept[site] = Kept(png: png, seen: Date())
            if kept.count > Self.maxSites {
                for (old, _) in kept.sorted(by: { $0.value.seen < $1.value.seen }).prefix(kept.count - Self.maxSites) { kept[old] = nil }
            }
            scheduleSave()
        }
        return image
    }

    /// The icon's bytes, read as they arrive: a declared length over the cap is refused up front, and the read
    /// stops the moment the cap is passed, so a page's icon server can't make the app buffer an endless body.
    static func body(of icon: URL, with session: URLSession, limit: Int = maxDownloadBytes) async -> Data? {
        guard let (bytes, response) = try? await session.bytes(from: icon, delegate: FaviconRedirectGuard()),
              (response as? HTTPURLResponse)?.statusCode ?? 0 < 400,
              response.expectedContentLength <= Int64(limit) else { return nil }
        var data = Data()
        do {
            for try await byte in bytes {
                data.append(byte)
                if data.count >= limit { return nil }
            }
        } catch { return nil }
        return data
    }

    static let maxDownloadBytes = 512_000

    /// A public-looking name can still point at loopback or the LAN: refuse when any address it
    /// resolves to isn't public. (A name that doesn't resolve simply fails to connect.)
    static func resolvesToPublic(_ url: URL) async -> Bool {
        guard let host = url.host else { return false }
        return await !Sanitize.resolvedAddresses(of: host).contains(where: Sanitize.isNonPublicAddress)
    }

    /// History forgot something: kept icons would still say which sites were in it.
    func forget(_ forgotten: History.Forgotten) {
        switch forgotten {
        case .all:
            kept.removeAll()
            fetched.removeAll()
            cache.removeAllObjects()
            byAddress.removeAllObjects()
            saveTask?.cancel()
            file?.delete()
            return
        case .since(let date): kept = kept.filter { $0.value.seen < date }
        case .before(let cutoff): kept = kept.filter { $0.value.seen >= cutoff }
        case .sites(let sites):
            for site in sites { kept[site] = nil; cache.removeObject(forKey: site as NSString) }
            byAddress.removeAllObjects()
        }
        scheduleSave()
    }

    /// At most 32 px: what the sidebar and lists draw, a few KB each.
    private static func smallPNG(_ image: NSImage) -> Data? {
        let side = 32
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }

    /// Waits for a scheduled save to finish (after its debounce), so a test can read the file.
    func savePending() async {
        await saveTask?.value
    }

    private func scheduleSave() {
        guard let file else { return }
        saveTask?.cancel()
        let snapshot = kept
        let ticket = file.reserve() // a forget(.all) after this snapshot drops it
        saveTask = Task {
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, let data = try? JSONEncoder().encode(snapshot) else { return }
            do { try await file.write(data, ticket: ticket) } catch { Log.app.error("Saving site icons failed") }
        }
    }
}

/// A site's icon. `fetch` is the icon address of a page that's open right now (it may be
/// downloaded); without it, only an icon kept from a visit is shown.
struct FaviconView: View {
    let page: URL?
    var fetch: URL? = nil
    var remember = true
    var size: CGFloat = 16
    @State private var image: NSImage?
    /// The site `image` belongs to: another site's icon is never left showing.
    @State private var imageSite: String?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().interpolation(.high)
            } else {
                Image(systemName: "globe").resizable().foregroundStyle(.tertiary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
        .task(id: [page, fetch]) {
            // Keep what's shown until there's something to replace it, so a navigation within a site doesn't
            // flash the globe; the icon cached for this exact address wins over the site's.
            let site = FaviconLoader.site(page)
            if let known = fetch.flatMap(FaviconLoader.shared.cached) ?? FaviconLoader.shared.icon(forPage: page) { image = known }
            else if site != imageSite { image = nil }
            imageSite = site
            // An open page asks for each icon address once a session; nothing else fetches.
            if let fetch, let fresh = await FaviconLoader.shared.fetch(fetch, forPage: page, remember: remember), !Task.isCancelled { image = fresh }
        }
    }
}


/// Every redirect hop gets the same checks as the first URL.
private final class FaviconRedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        guard let url = request.url, Sanitize.isFetchableFavicon(url), await FaviconLoader.resolvesToPublic(url) else { return nil }
        return request
    }
}
