import SwiftUI
import UIKit

/// Your Mac's screen, live: one long request to `/phone/screen` that the Mac keeps writing frames to
/// (4-byte big-endian length + a JPEG each; a 0 length carries an error message). Reconnects when it drops.
/// One ScreenFeed per Mac display (`ScreenFeeds`), so its picture stays put while its size changes (All ↔ one).
final class ScreenFeed: NSObject, ObservableObject, URLSessionDataDelegate {
    @Published private(set) var image: UIImage?
    @Published private(set) var live = false
    @Published private(set) var problem: String?

    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var request: URLRequest?
    private var buf = Data()
    private var want = false
    private var status = 0
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        return q
    }()

    func start(_ r: URLRequest?) {
        guard let r else { return }
        if want, request?.url == r.url, task != nil { return }   // already watching this
        stop()
        want = true
        request = r
        connect()
    }

    func stop() {
        want = false
        task?.cancel(); task = nil
        session?.invalidateAndCancel(); session = nil
        DispatchQueue.main.async { self.live = false }
    }

    private func connect() {
        guard want, let request else { return }
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 20      // no frame for 20 s on a busy screen = dropped; a still screen sends none, so reconnecting is fine
        c.timeoutIntervalForResource = 60 * 60
        let s = URLSession(configuration: c, delegate: self, delegateQueue: queue)
        session = s
        buf = Data()
        status = 0
        let t = s.dataTask(with: request)
        task = t
        t.resume()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        status = (response as? HTTPURLResponse)?.statusCode ?? 0
        completionHandler(.allow)
        if status == 200 { DispatchQueue.main.async { self.live = true; self.problem = nil } }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        buf.append(data)
        guard status == 200 else { return }
        var newest: Data?
        while buf.count >= 4 {
            let n = buf.prefix(4).reduce(0) { $0 << 8 | Int($1) }
            if n == 0 {   // an error from the Mac
                let msg = String(decoding: buf.dropFirst(4), as: UTF8.self)
                DispatchQueue.main.async { self.problem = msg.isEmpty ? "No screen." : msg }
                buf = Data()
                return
            }
            guard buf.count >= 4 + n else { break }
            newest = buf.subdata(in: buf.startIndex + 4 ..< buf.startIndex + 4 + n)
            buf.removeSubrange(buf.startIndex ..< buf.startIndex + 4 + n)
        }
        // Only the newest whole frame is shown; older ones that came in the same chunk are skipped.
        if let newest, let img = UIImage(data: newest)?.preparingForDisplay() {
            DispatchQueue.main.async { self.image = img }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let code = status
        let body = String(decoding: buf, as: UTF8.self)
        DispatchQueue.main.async {
            self.live = false
            if code == 401 { self.problem = "Not paired." }
            else if code != 200 && code != 0 { self.problem = body.isEmpty ? "Screen error \(code)." : body }
        }
        guard want, session === self.session else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.want, session === self.session else { return }
            self.connect()
        }
    }
}

/// A live feed per Mac display (key = the display's id; 0 = "the main one" for an Ollie that doesn't list displays).
/// Feeds not asked for in `run` are stopped; their last picture is kept for when they come back.
@MainActor
final class ScreenFeeds: ObservableObject {
    private var feeds: [Int: ScreenFeed] = [:]

    func feed(_ id: Int) -> ScreenFeed {
        if let f = feeds[id] { return f }
        let f = ScreenFeed()
        feeds[id] = f
        return f
    }

    func run(_ want: [Int: URLRequest]) {
        for (id, f) in feeds where want[id] == nil { f.stop() }
        for (id, r) in want { feed(id).start(r) }
    }

    func stopAll() { feeds.values.forEach { $0.stop() } }
}

/// Every display at once, side by side as they sit on the desk (left to right), each live. Tap one to watch just it.
struct AllScreensView: View {
    let displays: [MacLink.Display]
    let feeds: ScreenFeeds
    var pick: (Int) -> Void
    private let gap: CGFloat = 6

    var body: some View {
        GeometryReader { g in
            // One height for all, as big as fits: widths follow each display's shape.
            let total = displays.reduce(0) { $0 + $1.aspect }
            let h = min(g.size.height, (g.size.width - gap * CGFloat(max(displays.count - 1, 0))) / max(total, 0.1))
            HStack(spacing: gap) {
                ForEach(displays) { d in
                    ScreenTile(feed: feeds.feed(d.id), name: d.name)
                        .frame(width: h * d.aspect, height: h)
                        .contentShape(Rectangle())
                        .onTapGesture { pick(d.id) }
                        .accessibilityAddTraits(.isButton)
                        .accessibilityLabel("\(d.name). Tap to watch just this screen")
                }
            }
            .frame(width: g.size.width, height: g.size.height)
        }
    }
}

/// One display in the All view: its live picture and its name.
struct ScreenTile: View {
    @ObservedObject var feed: ScreenFeed
    let name: String

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Color(white: 0.12)
            if let img = feed.image {
                Image(uiImage: img).resizable().interpolation(.medium).aspectRatio(contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Text(feed.problem ?? "Connecting…").font(.caption2).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Text(name).font(.caption2.weight(.semibold)).foregroundStyle(.white)
                .padding(.horizontal, 6).padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.7)))
                .padding(5)
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(white: 0.3)))
    }
}

/// The live screen in the chat: tap it to turn the app sideways (full screen, with the talk controls).
/// With more than one display, swipe sideways to go to the next one (left to right, as they sit on the desk).
struct ScreenPanel: View {
    @ObservedObject var feed: ScreenFeed
    var onTap: () -> Void
    var onSwipe: ((Int) -> Void)? = nil

    var body: some View {
        ZStack {
            Color(white: 0.08)
            if let img = feed.image {
                Image(uiImage: img).resizable().interpolation(.medium).aspectRatio(contentMode: .fit)
            } else {
                Text(feed.problem ?? "Connecting to your screen…").font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).padding()
            }
            if feed.image != nil, !feed.live {
                VStack { HStack { Spacer(); Text("reconnecting").font(.caption2).padding(4).background(.black.opacity(0.7)) }; Spacer() }
            }
        }
        .aspectRatio(16 / 10, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(white: 0.25)))
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .gesture(DragGesture(minimumDistance: 24).onEnded { g in
            guard let onSwipe, abs(g.translation.width) > 50, abs(g.translation.width) > abs(g.translation.height) * 1.5 else { return }
            onSwipe(g.translation.width < 0 ? 1 : -1)   // finger moves left = the display to the right
        })
        .overlay(alignment: .bottomTrailing) {
            Image(systemName: "rectangle.landscape.rotate")
                .font(.system(size: 13)).padding(6)
                .background(Circle().fill(Color.black.opacity(0.6)))
                .padding(6).allowsHitTesting(false)
        }
        .accessibilityLabel("Your Mac's screen. Tap to turn sideways, full screen.")
    }
}

/// The screen as big as it goes (the landscape view): pinch to zoom, drag to look around, double-tap to zoom/fit.
/// With more than one display: a chip top left names the one shown (tap it for the next), and a sideways swipe
/// while not zoomed in goes to the next one.
struct ScreenFullView: View {
    @ObservedObject var feed: ScreenFeed
    var closeIcon = "xmark"
    var displayName: String? = nil
    var onSwipe: ((Int) -> Void)? = nil
    var onNext: (() -> Void)? = nil
    /// Shown instead of the one picture (the All view, every display side by side).
    var all: AnyView? = nil
    var close: () -> Void
    @State private var zoom: CGFloat = 1
    @State private var baseZoom: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var baseOffset: CGSize = .zero

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            if let all {
                all.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let img = feed.image {
                Image(uiImage: img).resizable().aspectRatio(contentMode: .fit)
                    .scaleEffect(zoom)
                    .offset(offset)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .gesture(
                        MagnifyGesture()
                            .onChanged { zoom = max(1, min(6, baseZoom * $0.magnification)) }
                            .onEnded { _ in baseZoom = zoom; if zoom == 1 { offset = .zero; baseOffset = .zero } }
                            .simultaneously(with: DragGesture()
                                .onChanged { g in
                                    guard zoom > 1 else { return }
                                    offset = CGSize(width: baseOffset.width + g.translation.width, height: baseOffset.height + g.translation.height)
                                }
                                .onEnded { g in
                                    baseOffset = offset
                                    if zoom == 1, let onSwipe, abs(g.translation.width) > 80,
                                       abs(g.translation.width) > abs(g.translation.height) * 1.5 {
                                        onSwipe(g.translation.width < 0 ? 1 : -1)
                                    }
                                })
                    )
                    .onTapGesture(count: 2) {
                        withAnimation(.easeOut(duration: 0.2)) {
                            if zoom > 1 { zoom = 1; offset = .zero } else { zoom = 2.5 }
                            baseZoom = zoom; baseOffset = offset
                        }
                    }
            } else {
                Text(feed.problem ?? "Connecting to your screen…").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Button(action: close) {
                Image(systemName: closeIcon).font(.system(size: 16, weight: .semibold)).frame(width: 40, height: 40)
                    .background(Circle().fill(Color.black.opacity(0.6)))
            }
            .foregroundStyle(.white)
            .padding(10)
            .accessibilityLabel("Back to the chat")
        }
        .overlay(alignment: .topLeading) {
            if let displayName, let onNext {
                Button(action: onNext) {
                    HStack(spacing: 5) {
                        Image(systemName: "display.2").font(.system(size: 12))
                        Text(displayName).font(.caption.weight(.semibold)).lineLimit(1)
                        Image(systemName: "chevron.right").font(.system(size: 10, weight: .bold))
                    }
                    .padding(.horizontal, 10).frame(height: 32)
                    .background(Capsule().fill(Color.black.opacity(0.6)))
                }
                .foregroundStyle(.white)
                .padding(10)
                .accessibilityLabel("Showing \(displayName). Next display")
            }
        }
        .onChange(of: displayName) { _, _ in zoom = 1; baseZoom = 1; offset = .zero; baseOffset = .zero }
        .statusBarHidden()
    }
}
