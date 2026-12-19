import BackgroundTasks
import SwiftUI
import UserNotifications

/// Questions Ollie on the Mac is waiting on (`Sources/Questions.swift` there): "Jamie wants dinner tonight. Want to go?"
/// They come with every `/phone/events` reply (`questions`). Each shows as a card above the chat with its answer
/// buttons and a reply box, and as a notification you can answer right from the lock screen (a button, or Reply to
/// type). The answer goes to `POST /phone/answer`, and Ollie picks the task back up with it.
///
/// While the app is closed iOS doesn't let it listen to the Mac, so a background refresh (`Questions.refreshID`, when
/// iOS allows, roughly every 15 min or more) looks for new questions too; the Mac also texts them to you.
struct Question: Identifiable, Equatable {
    let id: String
    let q: String
    let about: String
    let options: [String]
}

enum QuestionAlerts {
    static let refreshID = "local.ollie.phone.questions"
    private static var notified = Set<String>(UserDefaults.standard.stringArray(forKey: "questions.notified") ?? [])

    static func parse(_ o: [String: Any]) -> [Question]? {
        guard let list = o["questions"] as? [[String: Any]] else { return nil }
        return list.compactMap { d in
            guard let id = d["id"] as? String, let q = d["q"] as? String else { return nil }
            return Question(id: id, q: q, about: d["about"] as? String ?? "", options: d["options"] as? [String] ?? [])
        }
    }

    static func setUp() {
        let c = UNUserNotificationCenter.current()
        c.delegate = NotificationHandler.shared
        c.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
        BGTaskScheduler.shared.register(forTaskWithIdentifier: refreshID, using: nil) { task in
            guard let t = task as? BGAppRefreshTask else { task.setTaskCompleted(success: false); return }
            schedule()
            let work = Task {
                let ok = await check()
                t.setTaskCompleted(success: ok)
            }
            t.expirationHandler = { work.cancel() }
        }
    }

    /// Ask iOS for the next background look (it decides when).
    static func schedule() {
        let r = BGAppRefreshTaskRequest(identifier: refreshID)
        r.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(r)
    }

    /// One look at the Mac's open questions (background refresh): notify the new ones.
    static func check() async -> Bool {
        guard let (d, code) = try? await MacLink.standalone("/phone/events?after=0&wait=0", timeout: 20), code == 200,
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let qs = parse(o) else { return false }
        notify(qs)
        return true
    }

    /// A notification for each question not notified yet, with its options as buttons and a Reply box.
    static func notify(_ qs: [Question]) {
        let new = qs.filter { !notified.contains($0.id) }
        // Ids are reused after a while on the Mac (q1, q2…): forget ones that aren't open anymore.
        notified = notified.intersection(Set(qs.map(\.id))).union(new.map(\.id))
        UserDefaults.standard.set(Array(notified), forKey: "questions.notified")
        guard !new.isEmpty else { return }
        let c = UNUserNotificationCenter.current()
        c.getNotificationCategories { existing in
            var cats = existing.filter { cat in qs.contains { "q." + $0.id == cat.identifier } }
            for q in new {
                var actions: [UNNotificationAction] = q.options.prefix(3).enumerated().map { i, o in
                    UNNotificationAction(identifier: "opt.\(i)", title: o, options: [])
                }
                actions.append(UNTextInputNotificationAction(identifier: "reply", title: "Reply", options: [],
                                                             textInputButtonTitle: "Send", textInputPlaceholder: "Your answer"))
                cats.insert(UNNotificationCategory(identifier: "q." + q.id, actions: actions, intentIdentifiers: []))
            }
            c.setNotificationCategories(cats)
            for q in new {
                let content = UNMutableNotificationContent()
                content.title = "Ollie needs you"
                content.body = q.about.isEmpty ? q.q : "\(q.q)\n\(q.about)"
                content.sound = .default
                content.categoryIdentifier = "q." + q.id
                content.userInfo = ["id": q.id, "options": q.options]
                c.add(UNNotificationRequest(identifier: "q." + q.id, content: content, trigger: nil))
            }
        }
    }

    static func clear(_ id: String) {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["q." + id])
    }
}

/// Shows question notifications while the app is open too, and sends answers given on a notification.
final class NotificationHandler: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationHandler()

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions { [.banner, .sound] }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        guard let id = info["id"] as? String else { return }
        var text = ""
        if let r = response as? UNTextInputNotificationResponse { text = r.userText }
        else if response.actionIdentifier.hasPrefix("opt."), let i = Int(response.actionIdentifier.dropFirst(4)),
                let opts = info["options"] as? [String], i < opts.count { text = opts[i] }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }   // a plain tap opens the app
        _ = try? await MacLink.standalone("/phone/answer", method: "POST",
                                          body: try? JSONSerialization.data(withJSONObject: ["id": id, "text": text]), timeout: 25)
    }
}

/// A question card above the chat: the question, what it's about, one button per option, and a reply box.
struct QuestionCard: View {
    let question: Question
    let accent: Color
    let answer: (String) -> Void
    @State private var reply = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Ollie needs you", systemImage: "questionmark.bubble.fill")
                .font(.caption.weight(.semibold)).foregroundStyle(accent)
            Text(question.q).font(.body.weight(.medium))
            if !question.about.isEmpty {
                Text(question.about).font(.footnote).foregroundStyle(.secondary).lineLimit(4)
            }
            if !question.options.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(question.options, id: \.self) { o in
                            Button(o) { answer(o) }
                                .buttonStyle(.bordered).tint(accent).font(.subheadline)
                        }
                    }
                }
            }
            HStack {
                TextField("Answer…", text: $reply).textFieldStyle(.roundedBorder).submitLabel(.send)
                    .onSubmit(send)
                Button(action: send) { Image(systemName: "arrow.up.circle.fill").font(.title2) }
                    .tint(accent).disabled(reply.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color(white: 0.13)))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(accent.opacity(0.5), lineWidth: 1))
    }

    private func send() {
        let t = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        reply = ""
        answer(t)
    }
}
