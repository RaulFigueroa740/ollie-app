// Ollie's desktop widget (WidgetKit extension, built by build.sh into Ollie.app/Contents/PlugIns/OllieWidget.appex).
// It reads Ollie's state from GET http://127.0.0.1:8180/widget (Sources/DesktopWidget.swift) and redraws when Ollie asks.
// Buttons are links: ollie://widget/talk | stop | show. Plain dark card; the orb in the theme's colors is the only color.
import SwiftUI
import WidgetKit

// MARK: data

struct Snap: Decodable {
    var state = "idle"
    var title = "Ready"
    var busy = false
    var holding = false
    var step = ""
    var task = ""
    var ask = ""
    var reply = ""
    var model = ""
    var theme = ""
    var orb: [String] = []
    var running: [String] = []
    var questions: [String] = []
    var recent: [Line] = []
    var startedAt: Double?
    var askAt: Double?
    var replyAt: Double?

    enum CodingKeys: String, CodingKey {
        case state, title, busy, holding, step, task, ask, reply, model, theme, orb, running, questions, recent, startedAt, askAt, replyAt
    }

    struct Line: Decodable {
        var who: String
        var text: String
    }

    init() {}
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        func s(_ k: CodingKeys) -> String { (try? c.decode(String.self, forKey: k)) ?? "" }
        state = s(.state); title = s(.title); step = s(.step); task = s(.task); ask = s(.ask); reply = s(.reply)
        model = s(.model); theme = s(.theme)
        busy = (try? c.decode(Bool.self, forKey: .busy)) ?? false
        holding = (try? c.decode(Bool.self, forKey: .holding)) ?? false
        orb = (try? c.decode([String].self, forKey: .orb)) ?? []
        running = (try? c.decode([String].self, forKey: .running)) ?? []
        questions = (try? c.decode([String].self, forKey: .questions)) ?? []
        recent = (try? c.decode([Line].self, forKey: .recent)) ?? []
        startedAt = try? c.decode(Double.self, forKey: .startedAt)
        askAt = try? c.decode(Double.self, forKey: .askAt)
        replyAt = try? c.decode(Double.self, forKey: .replyAt)
    }

    static var sample: Snap {
        var s = Snap()
        s.ask = "What's the weather like this afternoon?"
        s.reply = "Sunny and 64 this afternoon, perfect for a walk."
        s.model = "Sonnet · medium"
        s.orb = ["22D3EE", "818CF8", "C084FC"]
        s.running = ["Watcher: Mom's texts"]
        s.replyAt = Date().addingTimeInterval(-240).timeIntervalSince1970
        s.recent = [Line(who: "you", text: "Open Spotify and play my liked songs"), Line(who: "ollie", text: "Playing your liked songs."),
                    Line(who: "you", text: s.ask), Line(who: "ollie", text: s.reply)]
        return s
    }
}

struct Entry: TimelineEntry {
    let date: Date
    let snap: Snap?    // nil = Ollie isn't running
}

struct Provider: TimelineProvider {
    func placeholder(in context: Context) -> Entry { Entry(date: Date(), snap: .sample) }

    func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) {
        if context.isPreview { completion(Entry(date: Date(), snap: .sample)); return }
        Self.fetch { completion(Entry(date: Date(), snap: $0)) }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
        Self.fetch { s in
            // Ollie asks for a redraw on every change; these are only the fallback.
            let now = Date()
            let next: TimeInterval = s == nil ? 300 : (s!.busy ? 60 : 900)
            // One entry a minute, so "4 min ago" stays right between refreshes (entries are free, refreshes aren't).
            let entries = (0..<60).map { Entry(date: now.addingTimeInterval(Double($0) * 60), snap: s) }
            completion(Timeline(entries: entries, policy: .after(now.addingTimeInterval(next))))
        }
    }

    static func fetch(_ done: @escaping (Snap?) -> Void) {
        var req = URLRequest(url: URL(string: "http://127.0.0.1:8180/widget")!, timeoutInterval: 3)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        URLSession.shared.dataTask(with: req) { d, r, _ in
            guard let d, (r as? HTTPURLResponse)?.statusCode == 200 else { done(nil); return }
            done(try? JSONDecoder().decode(Snap.self, from: d))
        }.resume()
    }
}

// MARK: pieces

extension Color {
    init(hex s: String) {
        let v = UInt32(s, radix: 16) ?? 0x888888
        self.init(red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }
}

/// Ollie's orb, still: the notch orb's core sphere (OrbView in main.swift) without the motion.
struct Orb: View {
    var colors: [Color]
    var size: CGFloat

    var body: some View {
        let pal = colors.count >= 3 ? colors : [Color(white: 0.55), Color(white: 0.35), Color(white: 0.7)]
        ZStack {
            Circle().fill(AngularGradient(gradient: Gradient(colors: pal + [pal[0]]), center: .center, angle: .degrees(40)))
            ForEach(0..<3, id: \.self) { i in
                let a = Double(i) * 2.1 + 0.6
                Circle()
                    .fill(pal[(i + 1) % pal.count])
                    .frame(width: size * 0.72, height: size * 0.72)
                    .offset(x: CGFloat(cos(a)) * size * 0.3, y: CGFloat(sin(a * 1.3)) * size * 0.3)
                    .blur(radius: size * 0.17)
                    .opacity(0.85)
            }
            Circle().fill(RadialGradient(colors: [.black.opacity(0), .black.opacity(0.45)], center: .center,
                                         startRadius: size * 0.28, endRadius: size * 0.55))
            Circle().fill(RadialGradient(colors: [.white.opacity(0.75), .white.opacity(0)], center: UnitPoint(x: 0.32, y: 0.26),
                                         startRadius: 0, endRadius: size * 0.24))
            Circle().strokeBorder(LinearGradient(colors: [.white.opacity(0.65), .white.opacity(0.04)],
                                                 startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: max(1, size * 0.018))
        }
        .compositingGroup()
        .frame(width: size, height: size)
        .clipShape(Circle())
    }
}

let gray = Color(white: 0.62)
let dim = Color(white: 0.42)

func ago(_ t: Double?) -> Date? { t.map { Date(timeIntervalSince1970: $0) } }

/// "just now", "4 min ago", "2 hr ago", seen from the entry's time.
func agoText(_ t: Double?, _ now: Date) -> String {
    guard let t else { return "" }
    let m = Int(now.timeIntervalSince1970 - t) / 60
    if m < 1 { return "just now" }
    if m < 60 { return "\(m) min ago" }
    if m < 60 * 24 { return "\(m / 60) hr ago" }
    return "\(m / 1440) d ago"
}

/// "Working · 0:42", "Ready", "Listening".
struct StatusLine: View {
    var s: Snap
    var body: some View {
        HStack(spacing: 4) {
            Text(s.title).foregroundStyle(.white)
            if s.busy, let d = ago(s.startedAt) {
                Text("·").foregroundStyle(dim)
                Text(d, style: .timer).foregroundStyle(gray).monospacedDigit()
            }
        }
        .font(.system(size: 13, weight: .semibold))
        .lineLimit(1)
    }
}

/// What's happening now, or the last exchange.
struct NowView: View {
    var s: Snap
    var lines: Int
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if s.holding {
                Text("Tap Talk again to send.").font(.system(size: 12)).foregroundStyle(gray)
            } else if s.busy {
                Text(s.task.isEmpty ? "On it" : s.task)
                    .font(.system(size: 12)).foregroundStyle(.white).lineLimit(2)
                if !s.step.isEmpty {
                    Text(s.step).font(.system(size: 11)).foregroundStyle(gray).lineLimit(1)
                }
            } else if !s.reply.isEmpty {
                if !s.ask.isEmpty {
                    Text("You: " + s.ask).font(.system(size: 11)).foregroundStyle(gray).lineLimit(1)
                }
                Text(s.reply).font(.system(size: 12)).foregroundStyle(.white).lineLimit(lines)
            } else {
                Text("Hold Fn and talk.").font(.system(size: 12)).foregroundStyle(gray)
            }
        }
    }
}

struct Chip: View {
    var label: String
    var url: String
    var body: some View {
        Link(destination: URL(string: url)!) {
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(Capsule().fill(Color.white.opacity(0.12)))
        }
    }
}

struct Buttons: View {
    var s: Snap
    var body: some View {
        HStack(spacing: 6) {
            Chip(label: s.holding ? "Send" : "Talk", url: "ollie://widget/talk")
            if s.busy || s.state == "speaking" { Chip(label: "Stop", url: "ollie://widget/stop") }
            Spacer(minLength: 0)
        }
    }
}

/// "2 running · 1 question"
func runningSummary(_ s: Snap) -> String {
    let q = s.questions.count, r = s.running.count - q
    var parts: [String] = []
    if r > 0 { parts.append("\(r) running") }
    if q > 0 { parts.append(q == 1 ? "1 question" : "\(q) questions") }
    return parts.joined(separator: " · ")
}

// MARK: sizes

struct OffView: View {
    var small: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Orb(colors: [], size: small ? 40 : 46).opacity(0.5)
            Spacer(minLength: 0)
            Text("Ollie is off").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
            Text("Click to open it.").font(.system(size: 11)).foregroundStyle(gray)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .widgetURL(URL(string: "ollie://widget/show"))
    }
}

struct SmallView: View {
    var s: Snap
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top) {
                Orb(colors: s.orb.map(Color.init(hex:)), size: 40)
                Spacer()
                if !s.questions.isEmpty {
                    Text("\(s.questions.count)").font(.system(size: 11, weight: .bold)).foregroundStyle(.black)
                        .frame(width: 18, height: 18).background(Circle().fill(.white))
                }
            }
            Spacer(minLength: 0)
            StatusLine(s: s)
            NowView(s: s, lines: 3)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        // The small size has no buttons: a click is talk / send (like tapping the notch orb).
        .widgetURL(URL(string: "ollie://widget/talk"))
    }
}

struct MediumView: View {
    var s: Snap
    var now: Date
    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(spacing: 8) {
                Link(destination: URL(string: "ollie://widget/talk")!) {
                    Orb(colors: s.orb.map(Color.init(hex:)), size: 54)
                }
                Text("Ollie").font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
            }
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    StatusLine(s: s)
                    Spacer(minLength: 4)
                    if !s.busy {
                        Text(agoText(s.replyAt, now)).font(.system(size: 10)).foregroundStyle(dim).lineLimit(1)
                    }
                }
                NowView(s: s, lines: 2)
                Spacer(minLength: 0)
                HStack {
                    Buttons(s: s)
                    Text(runningSummary(s).isEmpty ? s.model : runningSummary(s))
                        .font(.system(size: 10)).foregroundStyle(dim).lineLimit(1)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

struct LargeView: View {
    var s: Snap
    var now: Date
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Link(destination: URL(string: "ollie://widget/talk")!) {
                    Orb(colors: s.orb.map(Color.init(hex:)), size: 46)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Ollie").font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                    Text(s.model).font(.system(size: 11)).foregroundStyle(gray).lineLimit(1)
                }
                Spacer()
                StatusLine(s: s)
            }
            Divider().overlay(Color.white.opacity(0.12))
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(s.busy ? "NOW" : (s.recent.isEmpty ? "LAST" : "RECENT")).font(.system(size: 10, weight: .bold)).foregroundStyle(dim)
                    Spacer()
                    if !s.busy {
                        Text(agoText(s.replyAt, now)).font(.system(size: 10)).foregroundStyle(dim)
                    }
                }
                if s.busy || s.holding || s.recent.isEmpty {
                    NowView(s: s, lines: 5)
                } else {
                    ForEach(Array(s.recent.suffix(s.running.isEmpty ? 6 : 4).enumerated()), id: \.offset) { _, l in
                        Text(l.who == "you" ? "You: " + l.text : l.text)
                            .font(.system(size: l.who == "you" ? 11 : 12))
                            .foregroundStyle(l.who == "you" ? gray : .white)
                            .lineLimit(l.who == "you" ? 1 : 2)
                    }
                }
            }
            if !s.questions.isEmpty || !s.running.isEmpty {
                Divider().overlay(Color.white.opacity(0.12))
                VStack(alignment: .leading, spacing: 4) {
                    Text("RUNNING").font(.system(size: 10, weight: .bold)).foregroundStyle(dim)
                    ForEach(Array(s.running.prefix(5).enumerated()), id: \.offset) { _, line in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Circle().fill(gray).frame(width: 4, height: 4)
                            Text(line).font(.system(size: 11)).foregroundStyle(.white).lineLimit(1)
                        }
                    }
                    if s.running.count > 5 {
                        Text("and \(s.running.count - 5) more").font(.system(size: 10)).foregroundStyle(dim)
                    }
                }
            }
            Spacer(minLength: 0)
            Buttons(s: s)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

struct OllieWidgetView: View {
    @Environment(\.widgetFamily) var family
    var entry: Entry

    var body: some View {
        Group {
            if let s = entry.snap {
                switch family {
                case .systemSmall: SmallView(s: s)
                case .systemLarge, .systemExtraLarge: LargeView(s: s, now: entry.date)
                default: MediumView(s: s, now: entry.date)
                }
            } else {
                OffView(small: family == .systemSmall)
            }
        }
        .containerBackground(Color(white: 0.07), for: .widget)
    }
}

@main
struct OllieWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "OllieWidget", provider: Provider()) { OllieWidgetView(entry: $0) }
            .configurationDisplayName("Ollie")
            .description("What Ollie is doing, its last reply, and what's running. Talk and Stop buttons.")
            .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}
