// Video: making a video in one call, and recording the screen.
//
// "Make a video explaining what you do" used to take the brain ~3 minutes: hunting for ffmpeg, voicing lines with
// `say`, recording a browser, cutting, checking frames. Now it writes a short script and Ollie does the rest natively
// (AVFoundation; no ffmpeg needed):
//
//   POST /video   JSON {title, size, voice, captions, music, out, open, scenes:[…]}
//        Each scene: "say" (narration, in Ollie's own voice) plus ONE picture:
//          title / text / items   a plain card (dark background, white text)
//          image                   a picture file ("ollie" = the app's orb icon); with a title it sits above the words
//          shot                    an app's window as it is right now ("screen" = the whole display)
//          clip                    a video file (start, seconds, mute), e.g. a /record screen recording
//          html                    the brain's own page, drawn once at the video's size
//        A scene lasts as long as its narration (or "seconds"). The narration is burned in as captions unless
//        captions is false. size: landscape 1920x1080 (default), vertical 1080x1920, square 1080x1080, or "WxH".
//        Output: H.264 + AAC MP4, 30 fps, ready for X / Messages / anywhere. Default folder ~/Documents/Ollie/videos.
//
//   GET /record?seconds=15[&app=Safari][&audio=0][&out=…][&wait=1]   records the screen (or one app's window) to MP4,
//        with the Mac's sound. Returns at once; /record?stop=1 ends it early and gives the file; /record = status.
//
// Test without the app running: `Ollie --video spec.json` (prints the result and quits).

import AppKit
import AVFoundation
import WebKit
import ScreenCaptureKit
import CoreMedia
import CoreVideo
import CoreImage

enum VideoMaker {
    static let fps: Int32 = 30
    static let defaultDir = NSHomeDirectory() + "/Documents/Ollie/videos"
    private static let busy = NSLock()

    struct Scene {
        var say = "", title = "", text = ""
        var items: [String] = []
        var image: String?, html: String?, shot: String?, clip: String?
        var seconds: Double?
        var start = 0.0
        var mute = false, fill = false
        // Filled in while building.
        var narration: URL?
        var narrationSecs = 0.0
        var begin = 0.0, duration = 0.0
        var still: CGImage?
        var captions: [(from: Double, to: Double, text: String)] = []
    }

    // MARK: entry

    static func http(_ body: Data) throws -> String {
        guard let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            throw PlayError.msg(#"send JSON: {"title":"…","scenes":[{"say":"…","title":"…"},{"say":"…","image":"/path.png"}]}"#)
        }
        return try make(obj)
    }

    static func make(_ spec: [String: Any]) throws -> String {
        guard busy.`try`() else { throw PlayError.msg("a video is already being made; wait for it") }
        defer { busy.unlock() }
        let started = Date()
        let rawScenes = (spec["scenes"] as? [[String: Any]]) ?? []
        guard !rawScenes.isEmpty else { throw PlayError.msg("no scenes. Each scene needs \"say\" and/or a picture (title, text, items, image, shot, clip, html)") }
        guard rawScenes.count <= 60 else { throw PlayError.msg("too many scenes (60 at most)") }
        let size = try canvasSize(spec["size"] as? String)
        let wantCaptions = (spec["captions"] as? Bool) ?? true
        let title = (spec["title"] as? String) ?? ""

        var scenes: [Scene] = []
        for (i, r) in rawScenes.enumerated() {
            var s = Scene()
            s.say = ((r["say"] as? String) ?? (r["narration"] as? String) ?? "").trimmed
            s.title = ((r["title"] as? String) ?? "").trimmed
            s.text = ((r["text"] as? String) ?? "").trimmed
            s.items = ((r["items"] as? [Any]) ?? []).compactMap { $0 as? String }.map(\.trimmed).filter { !$0.isEmpty }
            s.image = (r["image"] as? String).flatMap { $0.trimmed.isEmpty ? nil : $0.trimmed }
            s.html = (r["html"] as? String).flatMap { $0.trimmed.isEmpty ? nil : $0 }
            s.shot = (r["shot"] as? String).flatMap { $0.trimmed.isEmpty ? nil : $0.trimmed }
            s.clip = ((r["clip"] as? String) ?? (r["video"] as? String)).flatMap { $0.trimmed.isEmpty ? nil : $0.trimmed }
            s.seconds = (r["seconds"] as? NSNumber)?.doubleValue
            s.start = max(0, (r["start"] as? NSNumber)?.doubleValue ?? 0)
            s.mute = (r["mute"] as? Bool) ?? false
            s.fill = ((r["fit"] as? String) ?? "") == "fill" || ((r["fill"] as? Bool) ?? false)
            if s.say.isEmpty, s.title.isEmpty, s.text.isEmpty, s.items.isEmpty, s.image == nil, s.html == nil, s.shot == nil, s.clip == nil {
                throw PlayError.msg("scene \(i + 1) is empty: give it \"say\" and/or a picture (title, text, items, image, shot, clip, html)")
            }
            if let c = s.clip {
                let p = FilePicker.expand(c)
                guard FileManager.default.fileExists(atPath: p) else { throw PlayError.msg("scene \(i + 1): clip not found: \(p)") }
                s.clip = p
            }
            if let im = s.image, im.lowercased() != "ollie" {
                let p = FilePicker.expand(im)
                guard FileManager.default.fileExists(atPath: p) else { throw PlayError.msg("scene \(i + 1): image not found: \(p)") }
                s.image = p
            }
            scenes.append(s)
        }

        let fm = FileManager.default
        let work = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ollie-video-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        // 1. Narration (Ollie's voice), one clip per scene.
        let voice = (spec["voice"] as? String).flatMap { $0.trimmed.isEmpty ? nil : $0.trimmed } ?? userVoice()
        var voiced = 0, usedKokoro = true
        for i in scenes.indices where !scenes[i].say.isEmpty {
            let (url, kokoro) = narrate(scenes[i].say, voice: voice, into: work, index: i)
            if let url, let secs = audioSeconds(url), secs > 0.05 {
                scenes[i].narration = url
                scenes[i].narrationSecs = secs
                voiced += 1
                if !kokoro { usedKokoro = false }
            }
        }

        // 2. Timing.
        let lead = 0.2, tail = 0.35
        var t = 0.0
        for i in scenes.indices {
            var d = scenes[i].seconds ?? 0
            if let clip = scenes[i].clip {
                let asset = AVURLAsset(url: URL(fileURLWithPath: clip))
                let total = CMTimeGetSeconds(asset.duration)
                guard total.isFinite, total > 0.05, asset.tracks(withMediaType: .video).first != nil else {
                    throw PlayError.msg("scene \(i + 1): \((clip as NSString).lastPathComponent) isn't a video I can read")
                }
                let avail = max(0.1, total - scenes[i].start)
                d = d > 0 ? min(d, max(avail, scenes[i].narrationSecs + lead + tail)) : avail
            }
            if scenes[i].narration != nil { d = max(d, scenes[i].narrationSecs + lead + tail) }
            if d <= 0 { d = 3 }
            scenes[i].begin = t
            scenes[i].duration = (d * Double(fps)).rounded() / Double(fps)
            t += scenes[i].duration
        }
        let total = t
        guard total <= 600 else { throw PlayError.msg("that's \(Int(total)) s; keep a video under 10 minutes") }

        // 3. Pictures.
        for i in scenes.indices where scenes[i].clip == nil {
            scenes[i].still = try still(for: scenes[i], index: i, size: size)
        }
        // Captions: the narration, a phrase at a time. Cards whose own words are the narration don't need them.
        if wantCaptions {
            for i in scenes.indices where scenes[i].narration != nil {
                let s = scenes[i]
                let bare = s.image == nil && s.html == nil && s.shot == nil && s.clip == nil && s.title.isEmpty && s.text.isEmpty && s.items.isEmpty
                if bare { continue }
                scenes[i].captions = captionTimes(s.say, from: lead, over: s.narrationSecs)
            }
        }

        // 4. Write the movie.
        let out = try outputURL(spec["out"] as? String, title: title)
        let tmp = work.appendingPathComponent("out.mp4")
        try write(scenes: scenes, size: size, total: total, music: (spec["music"] as? String).map(FilePicker.expand), lead: lead, to: tmp)
        try fm.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: out.path) { try fm.removeItem(at: out) }
        try fm.moveItem(at: tmp, to: out)

        if (spec["open"] as? Bool) ?? false {
            DispatchQueue.main.async { NSWorkspace.shared.open(out) }
        }
        let bytes = ((try? fm.attributesOfItem(atPath: out.path))?[.size] as? NSNumber)?.doubleValue ?? 0
        let took = Date().timeIntervalSince(started)
        olog("video: \(out.lastPathComponent), \(scenes.count) scenes, \(Int(total)) s, made in \(String(format: "%.1f", took)) s")
        var note = ""
        let wanted = scenes.filter { !$0.say.isEmpty }.count
        if voiced < wanted { note += " \(wanted - voiced) narration line(s) couldn't be voiced." }
        else if wanted > 0, !usedKokoro { note += " (Narrated with the system voice: Kokoro wasn't running.)" }
        return "saved \(out.path) (\(String(format: "%.0f", total)) s, \(Int(size.width))x\(Int(size.height)), " +
            "\(String(format: "%.1f", bytes / 1_000_000)) MB, \(scenes.count) scenes) in \(String(format: "%.1f", took)) s." + note
    }

    static func canvasSize(_ s: String?) throws -> CGSize {
        switch (s ?? "landscape").lowercased().trimmed {
        case "", "landscape", "wide", "16:9", "1080p", "youtube", "x", "twitter": return CGSize(width: 1920, height: 1080)
        case "vertical", "portrait", "9:16", "tiktok", "reels", "shorts", "story": return CGSize(width: 1080, height: 1920)
        case "square", "1:1", "instagram": return CGSize(width: 1080, height: 1080)
        case "720p": return CGSize(width: 1280, height: 720)
        case let v:
            let n = v.split(separator: "x").compactMap { Int($0) }
            guard n.count == 2, (160...3840).contains(n[0]), (160...3840).contains(n[1]) else {
                throw PlayError.msg("size: landscape, vertical, square, 720p, or WIDTHxHEIGHT")
            }
            return CGSize(width: n[0] / 2 * 2, height: n[1] / 2 * 2)
        }
    }

    static func outputURL(_ out: String?, title: String) throws -> URL {
        if let out, !out.trimmed.isEmpty {
            var p = FilePicker.expand(out)
            var dir: ObjCBool = false
            if FileManager.default.fileExists(atPath: p, isDirectory: &dir), dir.boolValue { p += "/" + slug(title) + ".mp4" }
            if !p.lowercased().hasSuffix(".mp4") && !p.lowercased().hasSuffix(".mov") && !p.lowercased().hasSuffix(".m4v") { p += ".mp4" }
            return URL(fileURLWithPath: p)
        }
        let df = DateFormatter(); df.dateFormat = "MMdd-HHmmss"
        return URL(fileURLWithPath: defaultDir).appendingPathComponent("\(slug(title))-\(df.string(from: Date())).mp4")
    }

    static func slug(_ s: String) -> String {
        let words = s.lowercased().map { $0.isLetter || $0.isNumber ? $0 : " " }
        let out = String(words).split(separator: " ").prefix(6).joined(separator: "-")
        return out.isEmpty ? "video" : out
    }

    // MARK: narration

    static func userVoice() -> String {
        if let id = UserDefaults.standard.string(forKey: "ollie.voice"), id.hasPrefix("kokoro:") { return String(id.dropFirst(7)) }
        return "af_heart"
    }

    /// (audio file, made with Kokoro?). Kokoro's warm server first; the system voice if it's not up.
    static func narrate(_ text: String, voice: String, into dir: URL, index: Int) -> (URL?, Bool) {
        var req = URLRequest(url: URL(string: "http://127.0.0.1:8179/tts")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 45
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["text": text, "voice": voice, "speed": 1.0])
        let sem = DispatchSemaphore(value: 0)
        var wav: Data?
        URLSession.shared.dataTask(with: req) { d, r, _ in
            if (r as? HTTPURLResponse)?.statusCode == 200, let d, d.count > 44 { wav = d }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 50)
        if let wav {
            let url = dir.appendingPathComponent("n\(index).wav")
            if (try? wav.write(to: url)) != nil { return (url, true) }
        }
        let url = dir.appendingPathComponent("n\(index).aiff")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        p.arguments = ["-o", url.path, text]
        do { try p.run(); p.waitUntilExit() } catch { return (nil, false) }
        return (FileManager.default.fileExists(atPath: url.path) ? url : nil, false)
    }

    static func audioSeconds(_ url: URL) -> Double? {
        guard let f = try? AVAudioFile(forReading: url), f.fileFormat.sampleRate > 0 else { return nil }
        return Double(f.length) / f.fileFormat.sampleRate
    }

    /// The narration in phrases of about 9 words, each timed by its share of the letters.
    static func captionTimes(_ say: String, from lead: Double, over secs: Double) -> [(from: Double, to: Double, text: String)] {
        let words = say.split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init)
        guard !words.isEmpty, secs > 0 else { return [] }
        var chunks: [String] = [], cur: [String] = []
        for w in words {
            cur.append(w)
            let ends = w.last.map { ".,!?;:".contains($0) } ?? false
            if cur.count >= 9 || (cur.count >= 4 && ends) { chunks.append(cur.joined(separator: " ")); cur = [] }
        }
        if !cur.isEmpty {
            if cur.count <= 2, let last = chunks.popLast() { chunks.append(last + " " + cur.joined(separator: " ")) }
            else { chunks.append(cur.joined(separator: " ")) }
        }
        let totalChars = Double(max(1, chunks.reduce(0) { $0 + $1.count }))
        var out: [(Double, Double, String)] = []
        var t = lead
        for c in chunks {
            let d = secs * Double(c.count) / totalChars
            out.append((t, t + d, c))
            t += d
        }
        if !out.isEmpty { out[out.count - 1].1 += 0.3 }
        return out.map { (from: $0.0, to: $0.1, text: $0.2) }
    }

    // MARK: drawing

    static let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    static let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    static let background = CGColor(srgbRed: 0.043, green: 0.043, blue: 0.05, alpha: 1)

    static func canvas(_ size: CGSize, clear: Bool = false, _ draw: (CGContext) -> Void) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                                  bytesPerRow: 0, space: srgb, bitmapInfo: bitmapInfo) else { return nil }
        if !clear { ctx.setFillColor(background); ctx.fill(CGRect(origin: .zero, size: size)) }
        ctx.interpolationQuality = .high
        draw(ctx)
        return ctx.makeImage()
    }

    static func fitRect(_ w: CGFloat, _ h: CGFloat, in box: CGRect, fill: Bool = false) -> CGRect {
        guard w > 0, h > 0 else { return box }
        let k = fill ? max(box.width / w, box.height / h) : min(box.width / w, box.height / h)
        let s = CGSize(width: w * k, height: h * k)
        return CGRect(x: box.midX - s.width / 2, y: box.midY - s.height / 2, width: s.width, height: s.height)
    }

    static func loadImage(_ path: String) -> CGImage? {
        if path.lowercased() == "ollie" {
            let icon: NSImage = onMain { NSApp?.applicationIconImage ?? NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath) }
            var r = CGRect(x: 0, y: 0, width: 1024, height: 1024)
            return icon.cgImage(forProposedRect: &r, context: nil, hints: nil)
        }
        let url = URL(fileURLWithPath: path)
        if let src = CGImageSourceCreateWithURL(url as CFURL, nil) {
            let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                         kCGImageSourceThumbnailMaxPixelSize: 2400]
            if let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) { return img }
        }
        if let ns = NSImage(contentsOf: url) {          // SVG, PDF, icns…
            var r = CGRect(origin: .zero, size: fitRect(ns.size.width, ns.size.height, in: CGRect(x: 0, y: 0, width: 1600, height: 1600)).size)
            return ns.cgImage(forProposedRect: &r, context: nil, hints: nil)
        }
        return nil
    }

    private static func para(_ align: NSTextAlignment, spacing: CGFloat = 0, indent: CGFloat = 0) -> NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.alignment = align
        p.lineBreakMode = .byWordWrapping
        p.paragraphSpacing = spacing
        p.headIndent = indent
        p.lineHeightMultiple = 1.06
        return p
    }

    /// Draws attributed text blocks stacked top to bottom, the stack centered vertically in `box` (y-up context).
    private static func drawStack(_ ctx: CGContext, _ blocks: [(NSAttributedString, CGFloat)], image: CGImage?, imageMax: CGSize, in box: CGRect) {
        let gc = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = gc
        defer { NSGraphicsContext.restoreGraphicsState() }
        let opts: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        var heights: [CGFloat] = []
        var total: CGFloat = 0
        for (s, gap) in blocks {
            let h = ceil(s.boundingRect(with: CGSize(width: box.width, height: 20_000), options: opts).height)
            heights.append(h)
            total += h + gap
        }
        var imgRect = CGRect.zero
        if let image {
            imgRect = fitRect(CGFloat(image.width), CGFloat(image.height), in: CGRect(origin: .zero, size: imageMax))
            total += imgRect.height + (blocks.isEmpty ? 0 : box.height * 0.05)
        }
        var y = box.midY + total / 2                    // top of the stack
        if let image {
            let r = CGRect(x: box.midX - imgRect.width / 2, y: y - imgRect.height, width: imgRect.width, height: imgRect.height)
            ctx.draw(image, in: r)
            y -= imgRect.height + box.height * 0.05
        }
        for (i, (s, gap)) in blocks.enumerated() {
            s.draw(with: CGRect(x: box.minX, y: y - heights[i], width: box.width, height: heights[i]), options: opts)
            y -= heights[i] + gap
        }
    }

    /// A plain card: optional picture, title, text, bulleted items. Dark background, white words, nothing else.
    static func card(size: CGSize, title: String, text: String, items: [String], image: CGImage?) -> CGImage? {
        let unit = min(size.width, size.height)
        let listed = !items.isEmpty
        let align: NSTextAlignment = listed ? .left : .center
        var blocks: [(NSAttributedString, CGFloat)] = []
        // Long titles and texts get smaller so the card never overflows.
        let titleSize = unit * (title.count > 40 ? 0.064 : 0.085)
        let bodyLen = text.count + items.reduce(0) { $0 + $1.count }
        let bodySize = unit * (bodyLen > 260 ? 0.036 : bodyLen > 140 ? 0.042 : 0.048)
        if !title.isEmpty {
            blocks.append((NSAttributedString(string: title, attributes: [
                .font: NSFont.systemFont(ofSize: titleSize, weight: .semibold), .foregroundColor: NSColor.white,
                .paragraphStyle: para(align), .kern: -titleSize * 0.012]), unit * 0.035))
        }
        if !text.isEmpty {
            let big = title.isEmpty && !listed && image == nil     // words only: make them the picture
            blocks.append((NSAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: big ? bodySize * 1.35 : bodySize, weight: big ? .medium : .regular),
                .foregroundColor: NSColor(white: big ? 1 : 0.8, alpha: 1), .paragraphStyle: para(align)]), unit * 0.035))
        }
        if listed {
            let bullet = "•  "
            let indent = (bullet as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: bodySize)]).width
            let s = NSMutableAttributedString()
            for (i, it) in items.prefix(8).enumerated() {
                s.append(NSAttributedString(string: bullet, attributes: [.font: NSFont.systemFont(ofSize: bodySize), .foregroundColor: NSColor(white: 0.5, alpha: 1)]))
                s.append(NSAttributedString(string: it + (i < min(items.count, 8) - 1 ? "\n" : ""), attributes: [
                    .font: NSFont.systemFont(ofSize: bodySize), .foregroundColor: NSColor(white: 0.92, alpha: 1)]))
            }
            s.addAttribute(.paragraphStyle, value: para(.left, spacing: bodySize * 0.45, indent: indent), range: NSRange(location: 0, length: s.length))
            blocks.append((s, 0))
        }
        if !blocks.isEmpty { blocks[blocks.count - 1].1 = 0 }
        return canvas(size) { ctx in
            let box = CGRect(x: size.width * 0.1, y: size.height * 0.08, width: size.width * 0.8, height: size.height * 0.84)
            let maxImg = blocks.isEmpty ? CGSize(width: box.width, height: box.height)
                                        : CGSize(width: box.width * 0.7, height: box.height * 0.42)
            drawStack(ctx, blocks, image: image, imageMax: maxImg, in: box)
        }
    }

    /// The caption strip for one phrase, on a clear background the size of the frame.
    static func captionImage(_ text: String, size: CGSize) -> CGImage? {
        let unit = min(size.width, size.height)
        let fs = unit * 0.042
        let s = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: fs, weight: .medium), .foregroundColor: NSColor.white, .paragraphStyle: para(.center)])
        let maxW = size.width * 0.8
        let opts: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        let b = s.boundingRect(with: CGSize(width: maxW, height: 20_000), options: opts)
        let pad = fs * 0.55
        let w = min(maxW, ceil(b.width)) + pad * 2, h = ceil(b.height) + pad * 1.4
        let r = CGRect(x: (size.width - w) / 2, y: size.height * 0.07, width: w, height: h)
        return canvas(size, clear: true) { ctx in
            ctx.setFillColor(CGColor(gray: 0, alpha: 0.68))
            ctx.addPath(CGPath(roundedRect: r, cornerWidth: fs * 0.35, cornerHeight: fs * 0.35, transform: nil))
            ctx.fillPath()
            let gc = NSGraphicsContext(cgContext: ctx, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = gc
            s.draw(with: CGRect(x: r.minX + pad, y: r.minY + pad * 0.7, width: w - pad * 2, height: ceil(b.height)), options: opts)
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    static func still(for s: Scene, index: Int, size: CGSize) throws -> CGImage {
        let full = CGRect(origin: .zero, size: size)
        if let html = s.html {
            guard let img = HTMLShot.render(html, size: size) else { throw PlayError.msg("scene \(index + 1): couldn't draw that html") }
            return canvas(size) { $0.draw(img, in: full) } ?? img
        }
        if let app = s.shot {
            guard Tracker.hasPermission() else { Tracker.askPermission(); throw PlayError.msg(String(Tracker.permissionError.dropFirst(7))) }
            let target: Tracker.Target
            do { target = try Tracker.resolve(app, wait: 2) } catch { throw PlayError.msg("scene \(index + 1): \(error.localizedDescription)") }
            let (img, _) = try Shot.capture(target, maxPixels: max(size.width, size.height), maxScale: 2)
            guard let out = canvas(size, { ctx in
                ctx.draw(img, in: fitRect(CGFloat(img.width), CGFloat(img.height), in: full.insetBy(dx: size.width * 0.03, dy: size.height * 0.03)))
            }) else { throw PlayError.msg("scene \(index + 1): couldn't draw the screenshot") }
            return out
        }
        var picture: CGImage?
        if let p = s.image {
            picture = loadImage(p)
            if picture == nil { throw PlayError.msg("scene \(index + 1): couldn't read the image \((p as NSString).lastPathComponent)") }
        }
        let hasWords = !s.title.isEmpty || !s.text.isEmpty || !s.items.isEmpty
        if let picture, !hasWords {
            // A picture alone fills the frame (fit by default; the orb icon stays a comfortable size).
            let isOrb = s.image?.lowercased() == "ollie"
            let box = isOrb ? full.insetBy(dx: size.width * 0.3, dy: size.height * 0.3) : full
            guard let out = canvas(size, { ctx in
                ctx.draw(picture, in: fitRect(CGFloat(picture.width), CGFloat(picture.height), in: box, fill: s.fill && !isOrb))
            }) else { throw PlayError.msg("scene \(index + 1): couldn't draw the image") }
            return out
        }
        // Words (with an optional picture above). No words and no picture: the narration itself is the card.
        let text = hasWords ? s.text : s.say
        guard let out = card(size: size, title: s.title, text: text, items: s.items, image: picture) else {
            throw PlayError.msg("scene \(index + 1): couldn't draw the card")
        }
        return out
    }

    // MARK: writing

    private static func fill(_ buf: CVPixelBuffer, _ draw: (CGContext, CGRect) -> Void) {
        CVPixelBufferLockBaseAddress(buf, [])
        defer { CVPixelBufferUnlockBaseAddress(buf, []) }
        let w = CVPixelBufferGetWidth(buf), h = CVPixelBufferGetHeight(buf)
        guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buf), width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(buf), space: srgb, bitmapInfo: bitmapInfo) else { return }
        ctx.interpolationQuality = .high
        draw(ctx, CGRect(x: 0, y: 0, width: w, height: h))
    }

    /// Reads a clip's frames in order, handing back the one showing at a given time.
    private final class ClipReader {
        let reader: AVAssetReader
        let output: AVAssetReaderTrackOutput
        let orientation: CGImagePropertyOrientation
        var current: CVPixelBuffer?
        private var next: (CVPixelBuffer, Double)?
        private var ended = false
        let start: Double

        init?(path: String, start: Double, duration: Double) {
            let asset = AVURLAsset(url: URL(fileURLWithPath: path))
            guard let track = asset.tracks(withMediaType: .video).first, let r = try? AVAssetReader(asset: asset) else { return nil }
            let o = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
            o.alwaysCopiesSampleData = false
            guard r.canAdd(o) else { return nil }
            r.add(o)
            r.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600), duration: CMTime(seconds: duration + 0.5, preferredTimescale: 600))
            guard r.startReading() else { return nil }
            reader = r; output = o; self.start = start
            let t = track.preferredTransform
            let angle = atan2(Double(t.b), Double(t.a)) * 180 / .pi
            switch Int(angle.rounded()) {
            case 90: orientation = .right
            case -90, 270: orientation = .left
            case 180, -180: orientation = .down
            default: orientation = .up
            }
        }

        /// The frame showing `t` seconds into the scene (the last one once the clip runs out).
        func frame(at t: Double) -> CVPixelBuffer? {
            let want = start + t
            while !ended {
                if next == nil {
                    guard let sb = output.copyNextSampleBuffer(), let px = CMSampleBufferGetImageBuffer(sb) else { ended = true; break }
                    next = (px, CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb)))
                }
                guard let n = next else { break }
                if n.1 <= want + 0.001 || current == nil { current = n.0; next = nil } else { break }
            }
            return current
        }
    }

    private static func write(scenes: [Scene], size: CGSize, total: Double, music: String?, lead: Double, to url: URL) throws {
        let W = Int(size.width), H = Int(size.height)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        let bitrate = min(12_000_000, max(2_000_000, W * H * 4))
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: W, AVVideoHeightKey: H,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bitrate, AVVideoMaxKeyFrameIntervalKey: 60,
                                              AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                                              AVVideoExpectedSourceFrameRateKey: Int(fps)] as [String: Any],
        ])
        vIn.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: vIn, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: W, kCVPixelBufferHeightKey as String: H,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        guard writer.canAdd(vIn) else { throw PlayError.msg("can't set up the video encoder") }
        writer.add(vIn)

        // Sound: narration at each scene's start, clip sound underneath, music quietly under everything.
        let comp = AVMutableComposition()
        var mixParams: [AVMutableAudioMixInputParameters] = []
        func track(volume: Float) -> AVMutableCompositionTrack? {
            guard let t = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { return nil }
            let p = AVMutableAudioMixInputParameters(track: t)
            p.setVolume(volume, at: .zero)
            mixParams.append(p)
            return t
        }
        func ct(_ s: Double) -> CMTime { CMTime(seconds: s, preferredTimescale: 44100) }
        if scenes.contains(where: { $0.narration != nil }), let nt = track(volume: 1) {
            for s in scenes {
                guard let u = s.narration else { continue }
                let a = AVURLAsset(url: u)
                guard let src = a.tracks(withMediaType: .audio).first else { continue }
                try? nt.insertTimeRange(CMTimeRange(start: .zero, duration: a.duration), of: src, at: ct(s.begin + lead))
            }
        }
        let clipsWithSound = scenes.filter { $0.clip != nil && !$0.mute }
        if !clipsWithSound.isEmpty {
            // Clip sound drops under narration, full volume without it: one track for each case.
            let loud = track(volume: 1), quiet = track(volume: 0.22)
            for s in clipsWithSound {
                let a = AVURLAsset(url: URL(fileURLWithPath: s.clip!))
                guard let src = a.tracks(withMediaType: .audio).first else { continue }
                let avail = max(0, CMTimeGetSeconds(a.duration) - s.start)
                let d = min(s.duration, avail)
                guard d > 0.05 else { continue }
                try? (s.narration != nil ? quiet : loud)?.insertTimeRange(CMTimeRange(start: ct(s.start), duration: ct(d)), of: src, at: ct(s.begin))
            }
        }
        if let music, FileManager.default.fileExists(atPath: music), let mt = track(volume: 0.14) {
            let a = AVURLAsset(url: URL(fileURLWithPath: music))
            if let src = a.tracks(withMediaType: .audio).first {
                let len = CMTimeGetSeconds(a.duration)
                var at = 0.0
                while len > 0.5, at < total {                       // loop it to the end of the video
                    let d = min(len, total - at)
                    try? mt.insertTimeRange(CMTimeRange(start: .zero, duration: ct(d)), of: src, at: ct(at))
                    at += d
                }
            }
        }
        let audioTracks = comp.tracks(withMediaType: .audio).filter { !$0.segments.isEmpty && CMTimeGetSeconds($0.timeRange.duration) > 0 }
        var aIn: AVAssetWriterInput?, aReader: AVAssetReader?, aOut: AVAssetReaderAudioMixOutput?
        if !audioTracks.isEmpty, let r = try? AVAssetReader(asset: comp) {
            let o = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ])
            let mix = AVMutableAudioMix()
            mix.inputParameters = mixParams.filter { p in audioTracks.contains { $0.trackID == p.trackID } }
            o.audioMix = mix
            let inp = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 128_000,
            ])
            inp.expectsMediaDataInRealTime = false
            if r.canAdd(o), writer.canAdd(inp) {
                r.add(o); writer.add(inp)
                aIn = inp; aReader = r; aOut = o
            }
        }

        guard writer.startWriting() else { throw PlayError.msg("couldn't start writing: \(writer.error?.localizedDescription ?? "unknown")") }
        writer.startSession(atSourceTime: .zero)
        aReader?.startReading()

        let frames = Int((total * Double(fps)).rounded())
        let group = DispatchGroup()
        let ci = CIContext(options: [.workingColorSpace: srgb])
        let fade = 7                                         // frames of cross-fade between pictures

        // Per-scene caches.
        var stillBuffers: [String: CVPixelBuffer] = [:]      // "scene|caption"
        var captionImages: [String: CGImage] = [:]
        var readers: [Int: ClipReader] = [:]
        var failed: String?

        func newBuffer() -> CVPixelBuffer? {
            guard let pool = adaptor.pixelBufferPool else { return nil }
            var b: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &b)
            return b
        }
        func caption(_ s: Scene, at local: Double) -> (String, CGImage)? {
            guard let c = s.captions.first(where: { local >= $0.from && local < $0.to }) else { return nil }
            if let img = captionImages[c.text] { return (c.text, img) }
            guard let img = captionImage(c.text, size: size) else { return nil }
            captionImages[c.text] = img
            return (c.text, img)
        }
        func sceneIndex(_ t: Double) -> Int {
            var i = 0
            while i + 1 < scenes.count, t >= scenes[i + 1].begin - 0.0001 { i += 1 }
            return i
        }
        func frame(_ n: Int) -> CVPixelBuffer? {
            let t = Double(n) / Double(fps)
            let i = sceneIndex(t)
            let s = scenes[i]
            let local = t - s.begin
            let cap = caption(s, at: local)
            if let clip = s.clip {
                if readers[i] == nil {
                    readers = readers.filter { $0.key >= i }     // earlier clips are done
                    readers[i] = ClipReader(path: clip, start: s.start, duration: s.duration)
                }
                guard let rd = readers[i], let src = rd.frame(at: local), let dst = newBuffer() else { return stillBuffers.values.first ?? newBuffer() }
                var img = CIImage(cvPixelBuffer: src).oriented(rd.orientation)
                let r = fitRect(img.extent.width, img.extent.height, in: CGRect(origin: .zero, size: size), fill: s.fill)
                img = img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
                    .transformed(by: CGAffineTransform(scaleX: r.width / img.extent.width, y: r.height / img.extent.height))
                    .transformed(by: CGAffineTransform(translationX: r.minX, y: r.minY))
                var out = img.composited(over: CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: CGRect(origin: .zero, size: size)))
                if let cap { out = CIImage(cgImage: cap.1).composited(over: out) }
                ci.render(out.cropped(to: CGRect(origin: .zero, size: size)), to: dst, bounds: CGRect(origin: .zero, size: size), colorSpace: srgb)
                return dst
            }
            guard let still = s.still else { return newBuffer() }
            let k = Int((local * Double(fps)).rounded())
            // Cross-fade in from the previous picture.
            if i > 0, k < fade, let prev = scenes[i - 1].still, let dst = newBuffer() {
                let a = CGFloat(k + 1) / CGFloat(fade + 1)
                fill(dst) { ctx, r in
                    ctx.draw(prev, in: r)
                    ctx.setAlpha(a)
                    ctx.draw(still, in: r)
                    if let cap { ctx.draw(cap.1, in: r) }
                }
                return dst
            }
            let key = "\(i)|\(cap?.0 ?? "")"
            if let b = stillBuffers[key] { return b }
            guard let dst = newBuffer() else { return nil }
            fill(dst) { ctx, r in
                ctx.draw(still, in: r)
                if let cap { ctx.draw(cap.1, in: r) }
            }
            stillBuffers = stillBuffers.filter { $0.key.hasPrefix("\(i)|") }
            stillBuffers[key] = dst
            return dst
        }

        var n = 0
        var videoDone = false
        group.enter()
        vIn.requestMediaDataWhenReady(on: DispatchQueue(label: "ollie.video.frames")) {
            while vIn.isReadyForMoreMediaData, !videoDone {
                if n >= frames || failed != nil || writer.status != .writing {
                    videoDone = true
                    vIn.markAsFinished()
                    group.leave()
                    return
                }
                autoreleasepool {
                    if let b = frame(n) {
                        if !adaptor.append(b, withPresentationTime: CMTime(value: CMTimeValue(n), timescale: fps)) {
                            failed = writer.error?.localizedDescription ?? "the encoder refused a frame"
                        }
                    } else {
                        failed = "couldn't draw frame \(n)"
                    }
                    n += 1
                }
            }
        }
        if let aIn, let aOut {
            var audioDone = false
            group.enter()
            aIn.requestMediaDataWhenReady(on: DispatchQueue(label: "ollie.video.sound")) {
                while aIn.isReadyForMoreMediaData, !audioDone {
                    if writer.status == .writing, let sb = aOut.copyNextSampleBuffer() {
                        aIn.append(sb)
                    } else {
                        audioDone = true
                        aIn.markAsFinished()
                        group.leave()
                        return
                    }
                }
            }
        }
        if group.wait(timeout: .now() + 600) == .timedOut { writer.cancelWriting(); throw PlayError.msg("making the video took too long") }
        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting { sem.signal() }
        _ = sem.wait(timeout: .now() + 60)
        if let failed { throw PlayError.msg("video failed: \(failed)") }
        guard writer.status == .completed else {
            throw PlayError.msg("video failed: \(writer.error?.localizedDescription ?? "the encoder stopped")")
        }
    }
}

// MARK: - HTML → picture

/// Draws a page the brain wrote, once, at the video's size (an off-screen WKWebView).
final class HTMLShot: NSObject, WKNavigationDelegate {
    private static var live: [HTMLShot] = []
    private var web: WKWebView?
    private var window: NSWindow?
    private var done: ((CGImage?) -> Void)?
    private var finished = false

    /// Call off the main thread.
    static func render(_ html: String, size: CGSize, timeout: Double = 10) -> CGImage? {
        let sem = DispatchSemaphore(value: 0)
        var out: CGImage?
        DispatchQueue.main.async {
            let s = HTMLShot()
            live.append(s)
            s.start(html, size: size) { img in
                out = img
                live.removeAll { $0 === s }
                sem.signal()
            }
        }
        _ = sem.wait(timeout: .now() + timeout + 1)
        return out
    }

    private func start(_ html: String, size: CGSize, _ done: @escaping (CGImage?) -> Void) {
        self.done = done
        let low = html.lowercased()
        let page = low.contains("<html") || low.contains("<body") ? html : """
        <!doctype html><html><head><meta charset="utf-8"><style>
        html,body{margin:0;width:\(Int(size.width))px;height:\(Int(size.height))px;overflow:hidden;background:#0b0b0d;color:#fff;
        font-family:-apple-system,system-ui,sans-serif}</style></head><body>\(html)</body></html>
        """
        let frame = CGRect(origin: .zero, size: size)
        let w = WKWebView(frame: frame, configuration: WKWebViewConfiguration())
        w.navigationDelegate = self
        // In a real (off-screen) window, so it lays out and paints.
        let win = NSWindow(contentRect: CGRect(x: -30_000, y: -30_000, width: size.width, height: size.height),
                           styleMask: [.borderless], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.ignoresMouseEvents = true
        win.contentView = w
        win.orderBack(nil)
        web = w; window = win
        w.loadHTMLString(page, baseURL: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 9) { [weak self] in self?.finish(nil) }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.snap() }
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish(nil) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finish(nil) }

    private func snap() {
        guard let web, !finished else { return }
        let cfg = WKSnapshotConfiguration()
        cfg.rect = web.bounds
        web.takeSnapshot(with: cfg) { [weak self] img, _ in
            var r = CGRect(origin: .zero, size: img?.size ?? .zero)
            self?.finish(img?.cgImage(forProposedRect: &r, context: nil, hints: nil))
        }
    }

    private func finish(_ img: CGImage?) {
        guard !finished else { return }
        finished = true
        window?.orderOut(nil)
        window?.contentView = nil
        web = nil; window = nil
        done?(img)
        done = nil
    }
}

// MARK: - /record

enum Recorder {
    static let defaultDir = NSHomeDirectory() + "/Documents/Ollie/recordings"

    static func http(_ path: String) throws -> String {
        guard #available(macOS 15.0, *) else { throw PlayError.msg("screen recording needs macOS 15 or later") }
        let q = ScreenServer.query(path)
        if q["stop"] != nil { return ScreenRecorder.shared.stop() }
        if q["seconds"] == nil, q["start"] == nil, q["app"] == nil { return ScreenRecorder.shared.status }
        guard Tracker.hasPermission() else { Tracker.askPermission(); throw PlayError.msg(String(Tracker.permissionError.dropFirst(7))) }
        let secs = min(600, max(1, q["seconds"].flatMap(Double.init) ?? 120))
        let audio = !["0", "false", "no"].contains(q["audio"] ?? "1")
        let msg = try ScreenRecorder.shared.start(app: q["app"] ?? "screen", seconds: secs, audio: audio, out: q["out"])
        if ["1", "true", "yes"].contains(q["wait"] ?? "") { return ScreenRecorder.shared.waitUntilDone(timeout: secs + 8) }
        return msg
    }
}

@available(macOS 15.0, *)
final class ScreenRecorder: NSObject, SCStreamDelegate, SCRecordingOutputDelegate {
    static let shared = ScreenRecorder()
    private let lock = NSLock()
    private var stream: SCStream?
    private var output: SCRecordingOutput?
    private var url: URL?
    private var began: Date?
    private var session = 0
    private var finished: DispatchSemaphore?
    private var stopping = false
    private var last = ""

    var status: String {
        lock.lock(); defer { lock.unlock() }
        if let began, let url { return "recording for \(Int(Date().timeIntervalSince(began))) s → \(url.path). Stop: /record?stop=1" }
        return last.isEmpty ? "not recording. Start: /record?seconds=15 (&app=Safari for one window)" : "not recording. Last: \(last)"
    }

    /// mic: also record the microphone (the journal: his voice, not just the Mac's sound).
    func start(app: String, seconds: Double, audio: Bool, out: String?, mic: Bool = false) throws -> String {
        lock.lock()
        if stream != nil { lock.unlock(); throw PlayError.msg("already recording; /record?stop=1 ends it") }
        lock.unlock()

        let content = try Tracker.content()
        let filter: SCContentFilter
        var pxW = 1920.0, pxH = 1080.0
        var what = "the screen"
        let a = app.lowercased().trimmed
        if a.isEmpty || a == "screen" || a == "display" {
            let ns = onMain { ScreenShow.targetScreen() }
            let id = ns?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
            guard let d = content.displays.first(where: { $0.displayID == id }) ?? content.displays.first else { throw PlayError.msg("no display found") }
            filter = SCContentFilter(display: d, excludingWindows: [])      // Ollie's notch and cards are part of the picture
            let scale = Double(ns?.backingScaleFactor ?? 2)
            pxW = Double(d.width) * scale; pxH = Double(d.height) * scale
        } else {
            let t = try Tracker.resolve(app, wait: 3)
            filter = t.filter
            let scale = Double(t.screen.backingScaleFactor)
            pxW = Double(t.frame.width) * scale; pxH = Double(t.frame.height) * scale
            what = t.name
        }
        // Within what X and most sites take as is: 1920x1200 (or 1200x1920 for a tall window).
        let k = pxW >= pxH ? min(1, 1920 / pxW, 1200 / pxH) : min(1, 1200 / pxW, 1920 / pxH)
        let cfg = SCStreamConfiguration()
        cfg.width = max(16, Int(pxW * k) / 2 * 2)
        cfg.height = max(16, Int(pxH * k) / 2 * 2)
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        cfg.showsCursor = true
        cfg.capturesAudio = audio
        if mic {
            cfg.captureMicrophone = true
            if let m = AVCaptureDevice.default(for: .audio) { cfg.microphoneCaptureDeviceID = m.uniqueID }
        }
        cfg.queueDepth = 6

        let dest: URL
        if let out, !out.trimmed.isEmpty {
            var p = FilePicker.expand(out)
            if !p.lowercased().hasSuffix(".mp4") && !p.lowercased().hasSuffix(".mov") { p += ".mp4" }
            dest = URL(fileURLWithPath: p)
        } else {
            let df = DateFormatter(); df.dateFormat = "MMdd-HHmmss"
            dest = URL(fileURLWithPath: Recorder.defaultDir).appendingPathComponent("screen-\(df.string(from: Date())).mp4")
        }
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: dest)

        let rc = SCRecordingOutputConfiguration()
        rc.outputURL = dest
        rc.outputFileType = dest.pathExtension.lowercased() == "mov" ? .mov : .mp4
        rc.videoCodecType = .h264
        let rec = SCRecordingOutput(configuration: rc, delegate: self)
        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addRecordingOutput(rec)
        let sem = DispatchSemaphore(value: 0)
        var err: Error?
        s.startCapture { e in err = e; sem.signal() }
        if sem.wait(timeout: .now() + 6) == .timedOut { throw PlayError.msg("the recording didn't start") }
        if let err { throw PlayError.msg("couldn't record: \(err.localizedDescription)") }

        lock.lock()
        stream = s; output = rec; url = dest; began = Date(); finished = DispatchSemaphore(value: 0)
        session += 1
        let mine = session
        lock.unlock()
        olog("record: \(what), \(cfg.width)x\(cfg.height), up to \(Int(seconds)) s → \(dest.lastPathComponent)")
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self else { return }
            self.lock.lock(); let same = self.session == mine && self.stream != nil; self.lock.unlock()
            if same { _ = self.stop() }
        }
        return "recording \(what) for \(Int(seconds)) s → \(dest.path). Stop early: curl -s \"localhost:\(Variant.port)/record?stop=1\""
    }

    @discardableResult
    func stop() -> String {
        lock.lock()
        guard let s = stream, let url, let began else { lock.unlock(); return last.isEmpty ? "not recording" : "not recording. Last: \(last)" }
        let fin = finished
        stream = nil; output = nil; self.url = nil; self.began = nil
        stopping = true
        lock.unlock()
        let secs = Date().timeIntervalSince(began)
        let sem = DispatchSemaphore(value: 0)
        s.stopCapture { _ in sem.signal() }
        _ = sem.wait(timeout: .now() + 8)
        _ = fin?.wait(timeout: .now() + 4)           // the file is finalized
        let bytes = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.doubleValue ?? 0
        let msg = bytes > 0 ? "saved \(url.path) (\(Int(secs.rounded())) s, \(String(format: "%.1f", bytes / 1_000_000)) MB)"
                            : "error: the recording came out empty (\(url.path))"
        lock.lock(); last = msg; stopping = false; lock.unlock()
        olog("record: \(msg)")
        return msg
    }

    func waitUntilDone(timeout: Double) -> String {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            lock.lock(); let on = stream != nil || stopping; let l = last; lock.unlock()
            if !on { return l.isEmpty ? "not recording" : l }
            usleep(200_000)
        }
        return stop()
    }

    func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        lock.lock(); let f = finished; lock.unlock()
        f?.signal()
    }
    func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        olog("record: failed: \(error.localizedDescription)")
        lock.lock(); let f = finished; lock.unlock()
        f?.signal()
    }
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.lock()
        let mine = self.stream === stream
        if mine { self.stream = nil; output = nil; url = nil; began = nil }
        let f = finished
        lock.unlock()
        if mine { olog("record: stopped: \(error.localizedDescription)"); f?.signal() }
    }
}
