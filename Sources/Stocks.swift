import AppKit
import SwiftUI

/// Stocks: small plain windows with a live price and a chart, one per stock (or crypto, ETF, index); several stack
/// down the right side of the screen. Say "Apple stock", "Apple, Tesla and Nvidia stock", "add Microsoft stock",
/// "stock price of Tesla this year" (fast path in `Ollie.command`, no model turn), ask the agent anything stock-ish
/// (it calls `GET /stock?q=apple,tesla&range=…` on 127.0.0.1:8180), or menu → Stocks.
/// A new request replaces the windows on screen; "add …" (or `&add=1`) keeps them and adds. At most `maxCards`.
/// Data: Yahoo Finance's public chart and search endpoints (no key). Each window refreshes every 15 s while its market is
/// open (60 s otherwise), has range buttons (1D 5D 1M 6M 1Y 5Y), and shows the price under the mouse on the chart.
/// Plain by design: solid dark box, white text, green/red only for up/down. Esc or × closes one; "close stocks" closes all.
final class Stocks {
    static let shared = Stocks()

    private(set) var cards: [StockCard] = []
    var isOn: Bool { !cards.isEmpty }
    static let size = NSSize(width: 340, height: 250)
    static let maxCards = 6

    static let ranges: [(id: String, label: String, interval: String)] = [
        ("1d", "1D", "2m"), ("5d", "5D", "15m"), ("1mo", "1M", "60m"), ("6mo", "6M", "1d"), ("1y", "1Y", "1d"), ("5y", "5Y", "1wk"),
    ]

    // MARK: data

    struct Quote {
        var symbol, name, currency: String
        var price, previousClose: Double
        var points: [(t: Double, v: Double)]   // epoch seconds, close
        var sessionStart, sessionEnd: Double?   // regular session (1D chart spans it)
        var marketOpen: Bool
        var marketTime: Date
        var range: String

        /// Change over the shown range: vs yesterday's close for 1D, vs the first point otherwise.
        var base: Double { range == "1d" ? previousClose : (points.first?.v ?? previousClose) }
        var change: Double { price - base }
        var percent: Double { base == 0 ? 0 : change / base * 100 }

        static func clean(_ name: String) -> String {
            var n = name
            if let short = ["Dow Jones Industrial Average": "The Dow", "NASDAQ Composite": "Nasdaq", "Russell 2000": "Russell",
                            "CBOE Volatility Index": "VIX"][n] { return short }
            for s in [", Inc.", " Inc.", " Inc", ", Corp.", " Corporation", " Corp.", " Holdings", " Ltd.", " Ltd", " plc", " PLC",
                      " Co.", " N.V.", " S.A.", " USD", " Class A", " Class B", " Common Stock"] where n.hasSuffix(s) {
                n = String(n.dropLast(s.count))
            }
            return n.trimmingCharacters(in: CharacterSet(charactersIn: " ,."))
        }
        var shortName: String { Self.clean(name) }

        /// One plain line for the agent (and the log).
        var summary: String {
            let dir = change >= 0 ? "up" : "down"
            let when = range == "1d" ? "today" : "over \(Stocks.ranges.first { $0.id == range }?.label ?? range)"
            return "\(name) (\(symbol)) \(Stocks.fmt(price)) \(currency), \(dir) \(Stocks.fmt(abs(change))) " +
                "(\(String(format: "%.2f", abs(percent)))%) \(when); market \(marketOpen ? "open" : "closed"). Shown in the stock window."
        }

        /// What Ollie says: "Apple's at 329.39, down 1%."
        var spoken: String {
            let p = abs(percent)
            let pct = p < 0.05 ? "flat" : "\(change >= 0 ? "up" : "down") \(p >= 10 ? String(format: "%.0f", p) : String(format: "%.1f", p))%"
            let said = price >= 1000 ? (NumberFormatter.localizedString(from: NSNumber(value: price.rounded()), number: .decimal)) : Stocks.fmt(price)
            return "\(shortName)'s at \(said), \(pct)."
        }
    }

    enum StockError: LocalizedError {
        case notFound(String), network(String)
        var errorDescription: String? {
            switch self {
            case .notFound(let q): return "no stock found for \"\(q)\""
            case .network(let m): return "couldn't get prices: \(m)"
            }
        }
    }

    static func fmt(_ v: Double) -> String {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.usesGroupingSeparator = true
        let d = v >= 1000 ? 2 : v >= 1 ? 2 : 4
        f.minimumFractionDigits = d
        f.maximumFractionDigits = d
        return f.string(from: NSNumber(value: v)) ?? String(format: "%.2f", v)
    }

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 6
        c.httpAdditionalHeaders = ["User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)"]
        return URLSession(configuration: c)
    }()

    /// Blocking GET → JSON object. Only called off the main thread.
    private static func getJSON(_ url: String) throws -> [String: Any] {
        guard let u = URL(string: url) else { throw StockError.network("bad url") }
        let sem = DispatchSemaphore(value: 0)
        var out: Data?, err: Error?
        session.dataTask(with: u) { d, _, e in out = d; err = e; sem.signal() }.resume()
        sem.wait()
        if let err { throw StockError.network(err.localizedDescription) }
        guard let d = out, let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else {
            throw StockError.network("bad reply")
        }
        return obj
    }

    /// Index names Yahoo's search doesn't map well (and how speech-to-text writes them).
    static let aliases: [String: String] = [
        "s&p 500": "^GSPC", "s&p": "^GSPC", "sp 500": "^GSPC", "s and p": "^GSPC", "s and p 500": "^GSPC", "sp500": "^GSPC",
        "s&p500": "^GSPC", "spx": "^GSPC", "dow": "^DJI", "dow jones": "^DJI", "the dow": "^DJI", "nasdaq": "^IXIC",
        "nasdaq composite": "^IXIC", "russell 2000": "^RUT", "russell": "^RUT", "vix": "^VIX",
        "johnson and johnson": "JNJ", "johnson & johnson": "JNJ", "j&j": "JNJ", "berkshire": "BRK-B", "berkshire hathaway": "BRK-B",
        "google": "GOOGL", "alphabet": "GOOGL", "facebook": "META", "meta": "META",
    ]

    private static var symbolCache: [String: String] = [:]
    private static let cacheLock = NSLock()

    /// "apple" → AAPL, "bitcoin" → BTC-USD, "tsla" → TSLA (Yahoo search; stocks, ETFs, crypto, indexes, funds).
    static func resolve(_ q: String) throws -> String {
        let key = q.lowercased().trimmed
        cacheLock.lock(); let hit = symbolCache[key]; cacheLock.unlock()
        if let hit { return hit }
        if let a = aliases[key.replacingOccurrences(of: "the ", with: "")] { return a }
        // "brk.b" / "brk-b": a class-share ticker, which search doesn't find; Yahoo writes it with a dash.
        if key.range(of: #"^[a-z]{1,5}[.-][a-z]$"#, options: .regularExpression) != nil {
            let t = key.uppercased().replacingOccurrences(of: ".", with: "-")
            if (try? fetch(t, range: "1d")) != nil { return t }
        }
        let enc = key.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? key
        let obj = try getJSON("https://query1.finance.yahoo.com/v1/finance/search?q=\(enc)&quotesCount=8&newsCount=0&listsCount=0")
        let ok: Set<String> = ["EQUITY", "ETF", "CRYPTOCURRENCY", "INDEX", "MUTUALFUND", "CURRENCY"]
        let quotes = (obj["quotes"] as? [[String: Any]] ?? []).filter {
            ok.contains($0["quoteType"] as? String ?? "") && ($0["symbol"] as? String) != nil
        }
        let upper = key.uppercased().replacingOccurrences(of: " ", with: "")
        // Exact ticker first, then a US listing (no ".TO"/".L" suffix), then whatever ranks first.
        let pick = quotes.first { ($0["symbol"] as? String) == upper }
            ?? quotes.first { !(($0["symbol"] as? String) ?? ".").contains(".") } ?? quotes.first
        guard let sym = pick?["symbol"] as? String else { throw StockError.notFound(q) }
        cacheLock.lock(); symbolCache[key] = sym; cacheLock.unlock()
        return sym
    }

    /// Price + chart points for one symbol over a range.
    static func fetch(_ symbol: String, range: String) throws -> Quote {
        let r = ranges.first { $0.id == range } ?? ranges[0]
        let enc = symbol.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-.="))) ?? symbol
        let obj = try getJSON("https://query1.finance.yahoo.com/v8/finance/chart/\(enc)?range=\(r.id)&interval=\(r.interval)&includePrePost=false")
        guard let chart = obj["chart"] as? [String: Any],
              let res = (chart["result"] as? [[String: Any]])?.first,
              let meta = res["meta"] as? [String: Any] else {
            let msg = ((obj["chart"] as? [String: Any])?["error"] as? [String: Any])?["description"] as? String
            throw msg != nil ? StockError.network(msg!) : StockError.notFound(symbol)
        }
        let ts = res["timestamp"] as? [Double] ?? []
        let closes = ((res["indicators"] as? [String: Any])?["quote"] as? [[String: Any]])?.first?["close"] as? [Any] ?? []
        var pts: [(t: Double, v: Double)] = []
        for (i, t) in ts.enumerated() where i < closes.count {
            if let v = closes[i] as? Double { pts.append((t, v)) }
        }
        let price = meta["regularMarketPrice"] as? Double ?? pts.last?.v ?? 0
        let prev = meta["previousClose"] as? Double ?? meta["chartPreviousClose"] as? Double ?? pts.first?.v ?? price
        let regular = (meta["currentTradingPeriod"] as? [String: Any])?["regular"] as? [String: Any]
        let start = regular?["start"] as? Double, end = regular?["end"] as? Double
        let now = Date().timeIntervalSince1970
        let type = meta["instrumentType"] as? String ?? ""
        let open = type == "CRYPTOCURRENCY" || (start != nil && end != nil && now >= start! && now <= end!)
        if range == "1d", let last = pts.last, abs(last.v - price) > 0 { pts.append((max(last.t, meta["regularMarketTime"] as? Double ?? last.t), price)) }
        return Quote(symbol: meta["symbol"] as? String ?? symbol,
                     name: meta["longName"] as? String ?? meta["shortName"] as? String ?? symbol,
                     currency: meta["currency"] as? String ?? "USD",
                     price: price, previousClose: prev, points: pts,
                     sessionStart: type == "CRYPTOCURRENCY" ? nil : start, sessionEnd: type == "CRYPTOCURRENCY" ? nil : end,
                     marketOpen: open,
                     marketTime: Date(timeIntervalSince1970: meta["regularMarketTime"] as? Double ?? now),
                     range: r.id)
    }

    /// Looks them all up (in parallel) and shows one window each. Blocking; call off the main thread.
    /// Ones that can't be found are skipped; throws only if none were found.
    @discardableResult
    func open(_ queries: [String], range: String = "1d", add: Bool = false) throws -> [Quote] {
        let qs = Array(queries.map { $0.trimmed }.filter { !$0.isEmpty }.prefix(Self.maxCards))
        guard !qs.isEmpty else { throw StockError.notFound("") }
        var results = [Result<Quote, Error>?](repeating: nil, count: qs.count)
        let lock = NSLock()
        var extra = [[Quote]](repeating: [], count: qs.count)
        DispatchQueue.concurrentPerform(iterations: qs.count) { i in
            let r = Result { try Self.fetch(try Self.resolve(qs[i]), range: range) }
            // "apple tesla" heard without a comma: try each word.
            var more: [Quote] = []
            if case .failure = r, qs[i].contains(" ") {
                more = qs[i].split(separator: " ").compactMap { try? Self.fetch(try Self.resolve(String($0)), range: range) }
            }
            lock.lock(); results[i] = r; extra[i] = more; lock.unlock()
        }
        var quotes: [Quote] = [], seen = Set<String>()
        for (i, r) in results.enumerated() {
            if case .success(let q)? = r, seen.insert(q.symbol).inserted { quotes.append(q) }
            for q in extra[i] where seen.insert(q.symbol).inserted { quotes.append(q) }
        }
        quotes = Array(quotes.prefix(Self.maxCards))
        guard !quotes.isEmpty else {
            if case .failure(let e)? = results.first { throw e }
            throw StockError.notFound(qs.joined(separator: ", "))
        }
        DispatchQueue.main.async { self.place(quotes, add: add) }
        olog("stocks: " + quotes.map { "\($0.symbol) \($0.price)" }.joined(separator: ", ") + " (\(range)\(add ? ", added" : ""))")
        return quotes
    }

    /// Same, async, for the voice fast path. Completion on main.
    func open(_ queries: [String], range: String, add: Bool, done: @escaping (Result<[Quote], Error>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Result { try self.open(queries, range: range, add: add) }
            DispatchQueue.main.async { done(r) }
        }
    }

    /// Puts the quotes on screen: reuses a symbol's window if it's open, drops the others unless adding.
    private func place(_ quotes: [Quote], add: Bool) {
        let want = Set(quotes.map(\.symbol))
        if !add { for c in cards where !want.contains(c.symbol) { c.close() }; cards.removeAll { !want.contains($0.symbol) } }
        for q in quotes {
            if let c = cards.first(where: { $0.symbol == q.symbol }) { c.update(q) } else { cards.append(StockCard(q)) }
        }
        while cards.count > Self.maxCards { cards.removeFirst().close() }
        layout()
    }

    /// Stacks the windows top-right, top to bottom, then another column to the left.
    private func layout() {
        let vf = (NSScreen.main ?? NSScreen.screens[0]).visibleFrame
        let gap: CGFloat = 10, w = Self.size.width, h = Self.size.height
        let perCol = max(1, Int((vf.height - 30 + gap) / (h + gap)))
        for (i, c) in cards.enumerated() {
            let col = CGFloat(i / perCol), row = CGFloat(i % perCol)
            c.show(at: NSPoint(x: vf.maxX - 24 - w - col * (w + gap), y: vf.maxY - 30 - h - row * (h + gap)))
        }
    }

    /// × or Esc on one window.
    func close(_ card: StockCard) {
        card.close()
        cards.removeAll { $0 === card }
        layout()
    }

    /// "close stocks": all of them.
    func hide() {
        guard !cards.isEmpty else { return }
        cards.forEach { $0.close() }
        cards = []
        olog("stocks: closed")
    }

    func toggle() {
        if isOn { hide(); return }
        open(["^GSPC"], range: "1d", add: false) { _ in }   // menu with nothing open: the S&P 500
    }

    /// What the agent hears back: one line per stock.
    var summary: String { cards.isEmpty ? "no stock windows open" : cards.compactMap { $0.model.quote?.summary }.joined(separator: "\n") }

    /// What Ollie says for several: "Apple down 1.1%, Tesla up 2%."
    static func spoken(_ quotes: [Quote]) -> String {
        if quotes.count == 1 { return quotes[0].spoken }
        let parts = quotes.map { q -> String in
            let p = abs(q.percent)
            return p < 0.05 ? "\(q.shortName) flat" : "\(q.shortName) \(q.change >= 0 ? "up" : "down") \(String(format: p >= 10 ? "%.0f" : "%.1f", p))%"
        }
        return parts.dropLast().joined(separator: ", ") + " and " + parts.last! + "."
    }

    // MARK: voice

    static let closePhrases: Set<String> = ["close stocks", "close the stocks", "hide stocks", "close stock", "close the stock",
                                            "close stock window", "close the stock window", "hide the stock window", "hide stock window",
                                            "close the stock chart", "close stock chart", "stocks off"]

    /// About the user's own money ("how much did I make today", "what's my portfolio at", "how are my stocks doing",
    /// "my E*TRADE"): that's the brain's PORTFOLIO job (read the E*TRADE tab), not a price window.
    static func isPortfolioAsk(_ text: String) -> Bool {
        let s = " " + text.lowercased().replacingOccurrences(of: "*", with: "").replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "?", with: "").replacingOccurrences(of: ",", with: " ")
            .replacingOccurrences(of: ".", with: " ").replacingOccurrences(of: "!", with: " ") + " "
        let words = [" portfolio", " etrade", " e trade", " my stocks ", " my stock ", " my shares ", " my positions ",
                     " my holdings ", " my balance ", " my account", " my investments ", " my money ",
                     " did i make ", " have i made ", " did i lose ", " have i lost ", " am i up ", " am i down ",
                     " i'm up ", " im up ", " i'm down ", " im down ", " my gains", " my losses",
                     " day's gain ", " days gain "]
        return words.contains { s.contains($0) }
    }

    /// "Apple stock", "Apple and Tesla stock", "add Nvidia stock", "stock price of Nvidia this year" →
    /// (queries, range, add). Nil for anything else, and for anything about buying/selling (that goes to the agent).
    static func spoken(_ norm: String) -> (queries: [String], range: String, add: Bool)? {
        var s = " " + norm.lowercased().replacingOccurrences(of: "s & p", with: "s&p").replacingOccurrences(of: "?", with: "").replacingOccurrences(of: ",", with: " and ") + " "
        for bad in [" buy ", " sell ", " short ", " trade ", " invest", " should ", " order ", " shares of ", " options "] where s.contains(bad) {
            return nil
        }
        if isPortfolioAsk(s) { return nil }
        var range = "1d"
        let ranges: [(String, String)] = [
            (" over the past five years", "5y"), (" over the last five years", "5y"), (" past five years", "5y"), (" five years", "5y"), (" 5 years", "5y"),
            (" over the past six months", "6mo"), (" past six months", "6mo"), (" six months", "6mo"), (" 6 months", "6mo"),
            (" over the past year", "1y"), (" over the last year", "1y"), (" past year", "1y"), (" this year", "1y"), (" for the year", "1y"),
            (" over the past month", "1mo"), (" past month", "1mo"), (" this month", "1mo"),
            (" over the past week", "5d"), (" past week", "5d"), (" this week", "5d"), (" for the week", "5d"),
            (" today", "1d"), (" right now", "1d"), (" now", "1d"),
        ]
        for (p, r) in ranges where s.contains(p + " ") {
            range = r
            s = s.replacingOccurrences(of: p + " ", with: " ")
            break
        }
        var w = s.split(separator: " ").map(String.init)
        var add = false
        while let f = w.first, ["add", "also", "plus"].contains(f) { add = true; w.removeFirst() }
        while let f = w.first, ["hey", "ollie", "olly", "please", "can", "you", "could", "show", "me", "pull", "up", "open", "get",
                                 "check", "what's", "whats", "what", "is", "how's", "hows", "how", "the", "a", "give", "bring",
                                 "look", "at", "put", "on", "screen", "quick"].contains(f) { w.removeFirst() }
        while let l = w.last, ["please", "doing", "at", "on", "screen", "my", "for", "me"].contains(l) { w.removeLast() }
        guard !w.isEmpty else { return nil }
        var name: [String] = []
        let line = w.joined(separator: " ")
        if aliases[line] != nil { return ([line], range, add) }   // "how's the S&P 500 doing", "the dow today"
        // "stock price of X", "stock for X", "chart of X stock"
        for lead in ["stock price of ", "stock price for ", "share price of ", "stock chart of ", "stock chart for ",
                     "stock of ", "stock for ", "price of ", "chart of ", "chart for "] where line.hasPrefix(lead) {
            name = String(line.dropFirst(lead.count)).split(separator: " ").map(String.init)
            break
        }
        // "X stock", "X's stock price", "X share price", "X stock chart"
        if name.isEmpty {
            for tail in [" stock price chart", " stock price", " share price", " stock chart", " stocks", " stock", " shares", " ticker"]
            where line.hasSuffix(tail) {
                name = String(line.dropLast(tail.count)).split(separator: " ").map(String.init)
                break
            }
        }
        while let l = name.last, ["stock", "stocks", "price", "prices", "chart", "doing"].contains(l) { name.removeLast() }
        while let f = name.first, ["the", "a"].contains(f) { name.removeFirst() }
        // "apple tesla and nvidia", "apple, tesla & amd", "apple vs microsoft"
        var queries: [String] = [], cur: [String] = []
        for t in name + ["and"] {
            if ["and", "&", "vs", "versus", "plus", "or"].contains(t) {
                if !cur.isEmpty { queries.append(cur.joined(separator: " ")); cur = [] }
            } else { cur.append(t) }
        }
        queries = queries.map { q in
            var q = q
            if q.hasSuffix("'s") { q = String(q.dropLast(2)) }
            if q.hasSuffix("s'") { q = String(q.dropLast(1)) }
            return q
        }
        if Set(queries).count < queries.count { queries = [name.joined(separator: " ")] }   // "johnson and johnson"
        let skip: Set<String> = ["my", "this", "that", "it", "your", "our", "some", "any", "all", "today's", "these", "those"]
        guard !queries.isEmpty, queries.count <= maxCards,
              queries.allSatisfy({ (1...4).contains($0.split(separator: " ").count) && !skip.contains($0) }) else { return nil }
        return (queries, range, add)
    }
}

/// One stock's window: its own model, panel and refresh timer.
final class StockCard {
    let model = StockModel()
    private var panel: StockPanel?
    private var timer: Timer?
    private(set) var symbol: String

    init(_ q: Stocks.Quote) {
        symbol = q.symbol
        model.quote = q
    }

    func update(_ q: Stocks.Quote) {
        symbol = q.symbol
        model.quote = q
        model.error = nil
        model.hover = nil
        schedule()
    }

    func show(at origin: NSPoint) {
        let p = panel ?? make()
        panel = p
        if p.isVisible {
            p.animator().setFrameOrigin(origin)
        } else {
            p.setFrameOrigin(origin)
            p.orderFrontRegardless()
        }
        schedule()
    }

    func close() {
        timer?.invalidate(); timer = nil
        panel?.orderOut(nil)
        panel = nil
    }

    /// Range button: reload the same symbol.
    func setRange(_ range: String) {
        let sym = symbol
        model.loadingRange = range
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Result { try Stocks.fetch(sym, range: range) }
            DispatchQueue.main.async {
                self.model.loadingRange = nil
                switch r {
                case .success(let q): self.update(q)
                case .failure(let e): self.model.error = e.localizedDescription
                }
            }
        }
    }

    private func refresh() {
        guard panel != nil, let q = model.quote, model.loadingRange == nil else { return }
        DispatchQueue.global(qos: .utility).async {
            guard let n = try? Stocks.fetch(q.symbol, range: q.range) else {
                DispatchQueue.main.async { self.schedule() }
                return
            }
            DispatchQueue.main.async {
                guard self.panel != nil, self.model.quote?.range == n.range else { return }
                self.update(n)
            }
        }
    }

    /// 15 s while the market is open, else 60 s.
    private func schedule() {
        timer?.invalidate()
        guard panel != nil else { return }
        let every: TimeInterval = model.quote?.marketOpen == true ? 15 : 60
        timer = Timer.scheduledTimer(withTimeInterval: every, repeats: false) { [weak self] _ in self?.refresh() }
    }

    private func make() -> StockPanel {
        let p = StockPanel(contentRect: NSRect(origin: .zero, size: Stocks.size),
                           styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.card = self
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .floating
        p.isMovableByWindowBackground = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let host = NSHostingView(rootView: StockView(close: { [weak self] in if let self { Stocks.shared.close(self) } },
                                                     pick: { [weak self] in self?.setRange($0) })
            .environmentObject(model))
        host.wantsLayer = true
        host.layer?.cornerRadius = 12
        host.layer?.masksToBounds = true
        p.contentView = host
        return p
    }
}

final class StockModel: ObservableObject {
    @Published var quote: Stocks.Quote?
    @Published var error: String?
    @Published var hover: Int?            // index into quote.points under the mouse
    @Published var loadingRange: String?
}

final class StockPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    weak var card: StockCard?
    /// Esc closes this one.
    override func cancelOperation(_ sender: Any?) { if let card { Stocks.shared.close(card) } }
}

struct StockView: View {
    @EnvironmentObject var m: StockModel
    var close: () -> Void
    var pick: (String) -> Void

    private static let up = Color(red: 0.2, green: 0.78, blue: 0.4)
    private static let down = Color(red: 0.95, green: 0.33, blue: 0.3)

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let q = m.quote {
                header(q)
                chart(q).frame(maxWidth: .infinity).frame(height: 110).padding(.top, 8)
                footer(q)
            } else {
                Text(m.error ?? "Loading…").font(.system(size: 13)).foregroundStyle(.white.opacity(0.5))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 10)
        .frame(width: 340, height: 250)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(white: 0.12))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.white.opacity(0.1), lineWidth: 1))
        )
        .environment(\.colorScheme, .dark)
    }

    private func header(_ q: Stocks.Quote) -> some View {
        let h = m.hover.flatMap { q.points.indices.contains($0) ? q.points[$0] : nil }
        let price = h?.v ?? q.price
        let change = price - q.base
        let pct = q.base == 0 ? 0 : change / q.base * 100
        let color = change >= 0 ? Self.up : Self.down
        return VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text(q.symbol).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white.opacity(0.85))
                Text(q.shortName).font(.system(size: 12)).foregroundStyle(.white.opacity(0.45)).lineLimit(1)
                Spacer()
                Button(action: close) {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.5))
                        .frame(width: 20, height: 20).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("Close (Esc)")
            }
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(Stocks.fmt(price)).font(.system(size: 26, weight: .semibold)).monospacedDigit().foregroundStyle(.white)
                Text(q.currency).font(.system(size: 11)).foregroundStyle(.white.opacity(0.4))
                Text("\(change >= 0 ? "+" : "−")\(Stocks.fmt(abs(change))) (\(String(format: "%.2f", abs(pct)))%)")
                    .font(.system(size: 13, weight: .medium)).monospacedDigit().foregroundStyle(color)
            }
            Text(h.map { Self.time($0.t, range: q.range) } ?? status(q))
                .font(.system(size: 11)).foregroundStyle(.white.opacity(0.4))
        }
    }

    private func status(_ q: Stocks.Quote) -> String {
        let f = DateFormatter()
        f.dateFormat = Calendar.current.isDateInToday(q.marketTime) ? "h:mm a" : "MMM d, h:mm a"
        let label = Stocks.ranges.first { $0.id == q.range }?.label ?? q.range
        return (q.marketOpen ? "Live · " : "Closed · ") + f.string(from: q.marketTime) + (q.range == "1d" ? "" : " · \(label) change")
    }

    private static func time(_ t: Double, range: String) -> String {
        let f = DateFormatter()
        f.dateFormat = range == "1d" ? "h:mm a" : (range == "5d" || range == "1mo") ? "MMM d, h:mm a" : "MMM d, yyyy"
        return f.string(from: Date(timeIntervalSince1970: t))
    }

    /// x positions: across the regular session for 1D (so the line fills in as the day goes), by index otherwise (no weekend gaps).
    private func xs(_ q: Stocks.Quote, width: CGFloat) -> [CGFloat] {
        let n = q.points.count
        if q.range == "1d", let s = q.sessionStart, let e = q.sessionEnd, e > s {
            return q.points.map { CGFloat(min(1, max(0, ($0.t - s) / (e - s)))) * width }
        }
        return q.points.indices.map { n > 1 ? CGFloat($0) / CGFloat(n - 1) * width : 0 }
    }

    private func chart(_ q: Stocks.Quote) -> some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let vals = q.points.map(\.v) + (q.range == "1d" ? [q.previousClose] : [])
            let lo = vals.min() ?? 0, hi = vals.max() ?? 1
            let span = max(hi - lo, max(abs(hi) * 0.002, 0.0001))
            let y: (Double) -> CGFloat = { h - 4 - CGFloat(($0 - lo) / span) * (h - 8) }
            let x = xs(q, width: w)
            let color = q.change >= 0 ? Self.up : Self.down
            ZStack(alignment: .topLeading) {
                if q.range == "1d" {
                    Path { p in p.move(to: CGPoint(x: 0, y: y(q.previousClose))); p.addLine(to: CGPoint(x: w, y: y(q.previousClose))) }
                        .stroke(.white.opacity(0.25), style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
                }
                Path { p in
                    for (i, pt) in q.points.enumerated() {
                        let c = CGPoint(x: x[i], y: y(pt.v))
                        if i == 0 { p.move(to: c) } else { p.addLine(to: c) }
                    }
                }
                .stroke(color, style: StrokeStyle(lineWidth: 1.6, lineJoin: .round))
                if let i = m.hover, q.points.indices.contains(i) {
                    Path { p in p.move(to: CGPoint(x: x[i], y: 0)); p.addLine(to: CGPoint(x: x[i], y: h)) }
                        .stroke(.white.opacity(0.35), lineWidth: 1)
                    Circle().fill(.white).frame(width: 6, height: 6).position(x: x[i], y: y(q.points[i].v))
                }
                if q.points.isEmpty {
                    Text("No chart data").font(.system(size: 11)).foregroundStyle(.white.opacity(0.4))
                        .frame(width: w, height: h)
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let loc):
                    guard !x.isEmpty else { return }
                    var best = 0
                    for (i, v) in x.enumerated() where abs(v - loc.x) < abs(x[best] - loc.x) { best = i }
                    m.hover = best
                case .ended: m.hover = nil
                }
            }
        }
    }

    private func footer(_ q: Stocks.Quote) -> some View {
        HStack(spacing: 4) {
            ForEach(Stocks.ranges, id: \.id) { r in
                let on = (m.loadingRange ?? q.range) == r.id
                Button { pick(r.id) } label: {
                    Text(r.label).font(.system(size: 11, weight: on ? .semibold : .regular))
                        .foregroundStyle(.white.opacity(on ? 0.95 : 0.45))
                        .frame(width: 34, height: 20)
                        .background(RoundedRectangle(cornerRadius: 5).fill(.white.opacity(on ? 0.12 : 0)))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Spacer()
            if let e = m.error {
                Text(e).font(.system(size: 10)).foregroundStyle(Self.down.opacity(0.8)).lineLimit(1)
            }
        }
        .padding(.top, 8)
    }
}
