import Foundation
import AppKit
import AVFoundation

// Power Tools — fully-local voice dictation for macOS 26+.
// No arguments: run the menu-bar app. Subcommands below are for testing/administration.

/// Run async work to completion from the synchronous CLI entry point.
/// Detached so nothing accidentally hops onto the (blocked) main actor.
func runBlocking<T: Sendable>(_ op: @Sendable @escaping () async throws -> T) throws -> T {
    let box = ResultBox<T>()
    let sem = DispatchSemaphore(value: 0)
    Task.detached {
        do { box.result = .success(try await op()) }
        catch { box.result = .failure(error) }
        sem.signal()
    }
    sem.wait()
    return try box.result!.get()
}

final class ResultBox<T>: @unchecked Sendable {
    var result: Result<T, Error>?
}

/// Helpers for `trackpad-tap-test` — a C event-tap callback can't capture, so
/// the timestamp base and the formatter live here at file scope.
enum TapProbe {
    nonisolated(unsafe) static var t0: CFAbsoluteTime = 0
    static func stamp() -> String { String(format: "%7.3f", CFAbsoluteTimeGetCurrent() - t0) }
    static func line(type: CGEventType, event: CGEvent) -> String {
        let name: String
        switch type {
        case .leftMouseDown: name = "L-down"
        case .leftMouseUp: name = "L-up"
        case .rightMouseDown: name = "R-down"
        case .rightMouseUp: name = "R-up"
        case .otherMouseDown: name = "M-down"
        case .otherMouseUp: name = "M-up"
        default: name = "type\(type.rawValue)"
        }
        var mods = ""
        if event.flags.contains(.maskAlternate) { mods += "⌥" }
        if event.flags.contains(.maskShift) { mods += "⇧" }
        if event.flags.contains(.maskCommand) { mods += "⌘" }
        if event.flags.contains(.maskControl) { mods += "⌃" }
        let clicks = event.getIntegerValueField(.mouseEventClickState)
        let p = event.location
        return "\(stamp())  mouse \(name)\(mods.isEmpty ? "" : " " + mods)  clicks=\(clicks)  at=(\(Int(p.x)),\(Int(p.y)))"
    }
}

let args = Array(CommandLine.arguments.dropFirst())

func usage() -> Never {
    print("""
    grc-whisper — fully-local voice dictation (hold a key, speak, release)

    usage:
      grc-whisper                     run the menu-bar app
      grc-whisper transcribe <file> [--engine apple|parakeet]   transcribe an audio file (engine test)
      grc-whisper polish <text>       run the cleanup pipeline on text (LLM test)
      grc-whisper doctor              check permissions and on-device models
      grc-whisper trackpad-tap-test [seconds] [fingers...]   probe the tap detector + mouse events
                                      e.g. `trackpad-tap-test 30 3 4 5` to see which counts land
      grc-whisper dict add <term> [misheard,variants]
      grc-whisper dict rm <term>
      grc-whisper dict list
      grc-whisper history [n]         show recent transcriptions
      grc-whisper menu-chords <bundle-id>   walk a running app's menu bar, print its chord codes
    """)
    exit(1)
}

switch args.first {
case nil, "run":
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }

case "transcribe":
    guard args.count >= 2 else { usage() }
    let url = URL(fileURLWithPath: args[1])
    guard FileManager.default.fileExists(atPath: url.path) else {
        print("no such file: \(url.path)"); exit(1)
    }
    let locale = Locale(identifier: Config.load().localeIdentifier)
    let requestedEngine: Config.ASREngine
    if let flagIndex = args.firstIndex(of: "--engine"), args.count > flagIndex + 1 {
        guard let parsed = Config.ASREngine(rawValue: args[flagIndex + 1]) else {
            print("unknown engine \(args[flagIndex + 1]) — expected apple or parakeet"); exit(1)
        }
        requestedEngine = parsed
    } else {
        requestedEngine = .apple
    }
    let paced = args.contains("--paced")
    // Same dictionary-driven vocab boosting as the app, so CLI tests exercise it.
    ParakeetEngine.vocabTermsProvider = { Store().dictionary() }
    do {
        let started = Date()
        // resolveEngineType() is called INSIDE the closure so only the Sendable
        // enum crosses the @Sendable boundary, not the (non-Sendable) metatype.
        let text = try runBlocking { try await transcribeFile(url: url, locale: locale, engine: resolveEngineType(requestedEngine), paced: paced) }
        let elapsed = String(format: "%.2f", Date().timeIntervalSince(started))
        FileHandle.standardError.write("(transcribed in \(elapsed)s)\n".data(using: .utf8)!)
        print(text)
    } catch {
        print("transcription failed: \(error)"); exit(1)
    }

case "polish":
    guard args.count >= 2 else { usage() }
    let input = args.dropFirst().joined(separator: " ")
    let store = Store()
    let cfg = Config.load()
    let text = try! runBlocking {
        let polisher = Polisher(store: store)
        return await polisher.polish(input, config: cfg, appName: "Terminal")
    }
    print(text)

case "rewrite":
    // grc-whisper rewrite "<instruction>" "<text to transform>"  (AI command mode)
    guard args.count >= 3 else { usage() }
    let store = Store()
    let cfg = Config.load()
    let out = try! runBlocking {
        let p = Polisher(store: store)
        return await p.rewrite(instruction: args[1], selection: args[2], config: cfg) ?? "(rewrite failed)"
    }
    print(out)

case "chat":
    // grc-whisper chat "<message>"  — smoke-test the streaming AI chat backend.
    guard args.count >= 2 else { usage() }
    let msg = args.dropFirst().joined(separator: " ")
    guard let key = Keychain.get("claude"), !key.isEmpty else {
        print("no Claude key saved (add one in Settings ▸ AI)"); exit(1)
    }
    let cfg = Config.load()
    do {
        let reply = try runBlocking {
            try await CloudPolish.claudeChatStream(
                messages: [["role": "user", "content": msg]],
                system: "You are a helpful assistant.",
                model: cfg.claudeModel, apiKey: key, onUpdate: { _ in })
        }
        print(reply)
    } catch {
        print("chat failed: \(error)"); exit(1)
    }

case "ocr":
    // grc-whisper ocr <image>  — OCR an image file (tests table reconstruction)
    guard args.count >= 2, let png = try? Data(contentsOf: URL(fileURLWithPath: args[1])) else { usage() }
    print(ScreenCapture.ocr(png))

case "lens":
    // grc-whisper lens <image>  — print the Google Lens results URL (test)
    guard args.count >= 2, let png = try? Data(contentsOf: URL(fileURLWithPath: args[1])) else { usage() }
    let url = try! runBlocking { await ScreenCapture.googleLensURL(png) }
    print(url?.absoluteString ?? "(lens upload failed)")

case "settings-preview":
    // settings-preview [out.png] [light|dark] [tabIndex] [height]
    MainActor.assumeIsolated {
        var cfg = Config.load()
        if args.count >= 3, args[2] == "light" { cfg.appearance = .light }
        if args.count >= 3, args[2] == "dark" { cfg.appearance = .dark }
        let sc = SettingsWindowController(store: Store(), config: cfg, onConfigChange: { _ in })
        if args.count >= 4, let tab = Int(args[3]) { sc.selectTab(tab) }
        guard let window = sc.window else { exit(1) }
        let previewH = args.count >= 5 ? Int(args[4]) ?? 640 : 640
        window.setContentSize(NSSize(width: 660, height: CGFloat(previewH)))
        window.layoutIfNeeded()
        guard let content = window.contentView else { exit(1) }
        content.layoutSubtreeIfNeeded()
        if let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
            content.cacheDisplay(in: content.bounds, to: rep)
            if let data = rep.representation(using: .png, properties: [:]) {
                try? data.write(to: URL(fileURLWithPath: args.count >= 2 ? args[1] : "settings.png"))
                print("wrote")
            }
        }
    }

case "render-window":
    // Offscreen preview of the window-organizer overlay state.
    let out = args.count >= 2 ? args[1] : "window-preview.png"
    let dark = args.count >= 3 && args[2] == "dark"
    MainActor.assumeIsolated {
        let content = OverlayPanel.buildWindowContent(
            dark: dark, region: CGRect(x: 0, y: 0, width: 1.0 / 3.0, height: 1), label: "Left ⅓")
        guard let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { exit(1) }
        content.cacheDisplay(in: content.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: out)); print("wrote \(out)")
        }
    }

case "findmouse-preview":
    let out = args.count >= 2 ? args[1] : "findmouse-preview.png"
    MainActor.assumeIsolated {
        let W: CGFloat = 1200, H: CGFloat = 760
        let img = NSImage(size: NSSize(width: W, height: H))
        img.lockFocus()
        NSColor(white: 0.82, alpha: 1).setFill(); NSRect(x: 0, y: 0, width: W, height: H).fill()
        NSColor.white.setFill(); NSRect(x: 120, y: 160, width: 420, height: 320).fill()
        NSColor(white: 0.95, alpha: 1).setFill(); NSRect(x: 680, y: 260, width: 440, height: 360).fill()
        let fm = FindMouseView(frame: NSRect(x: 0, y: 0, width: W, height: H))
        fm.point = NSPoint(x: W * 0.62, y: H * 0.5); fm.alpha = 1; fm.converge = 0.45
        fm.draw(fm.bounds)
        img.unlockFocus()
        let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
        try? rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
        print("wrote \(out)")
    }

case "advpaste-preview", "advancedpaste-preview":
    // Offscreen render of the hold + P drawer. Flags: light · --text <file> ·
    // --html <file> · --image <png> · --filter <words> · --down <n> (move the
    // highlight n rows, so the preview shows that option).
    let out = args.count >= 2 && !args[1].hasPrefix("-") ? args[1] : "advpaste-preview.png"
    func flag(_ name: String) -> String? {
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
        return args[i + 1]
    }
    let dark = !args.contains("light")
    let text = flag("--text").flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }
        ?? "Doug Lepping <dlepping@example.com>; Willie Meredith <wmeredith@example.com>"
    let html = flag("--html").flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }
    let image = flag("--image").flatMap { FileManager.default.contents(atPath: $0) }
    MainActor.assumeIsolated {
        let input = PasteInput(text: text.trimmingCharacters(in: .whitespacesAndNewlines), html: html, rtf: nil, image: image)
        let v = PasteDrawerView(input: input, dark: dark)
        v.frame = NSRect(origin: .zero, size: v.fittingSize)
        if let f = flag("--filter") { for ch in f { v.handleKey(0, chars: String(ch)) } }
        for _ in 0..<(Int(flag("--down") ?? "0") ?? 0) { v.handleKey(125, chars: "") }
        if image != nil { RunLoop.main.run(until: Date().addingTimeInterval(2)) }   // background OCR
        v.layoutSubtreeIfNeeded()
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { exit(1) }
        v.cacheDisplay(in: v.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) { try? data.write(to: URL(fileURLWithPath: out)); print("wrote \(out)") }
    }

case "diarize-test":
    // Room speakers end to end: <dir> holds NN-A.aiff / NN-B.aiff sentences
    // (two voices, in order) and enroll-A*.aiff (voice A alone). Builds one
    // "meeting" with 0.7 s gaps, enrolls A as "Me", streams it through
    // RoomDiarizer in mic-sized buffers, then labels each sentence.
    guard args.count >= 2 else { print("usage: diarize-test <dir>"); exit(2) }
    let dir = URL(fileURLWithPath: args[1])
    let files = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
    let conv = AudioConverter(sampleRate: 16_000)
    func load(_ name: String) -> [Float] { (try? conv.resampleAudioFile(dir.appendingPathComponent(name))) ?? [] }
    let enroll = files.filter { $0.hasPrefix("enroll-A") }.flatMap { load($0) }
    var mix: [Float] = []
    var spans: [(who: String, from: Double, to: Double)] = []
    for f in files where f.first?.isNumber == true {
        let a = load(f)
        let from = Double(mix.count) / 16_000
        mix += a
        spans.append((String(f.split(separator: "-")[1].prefix(1)), from, Double(mix.count) / 16_000))
        mix += [Float](repeating: 0, count: 11_200)
    }
    print("meeting \(String(format: "%.1f", Double(mix.count) / 16_000)) s, \(spans.count) sentences, enrollment \(String(format: "%.1f", Double(enroll.count) / 16_000)) s")
    do {
        let t0 = Date()
        let models = try runBlocking { try await RoomDiarizer.models() }
        print("models ready in \(String(format: "%.1f", Date().timeIntervalSince(t0))) s")
        let room = RoomDiarizer(models: models, enrollment: args.contains("--no-enroll") ? nil : enroll, clockStart: 0)
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let t1 = Date()
        var i = 0
        while i < mix.count {
            let n = min(Int(ProcessInfo.processInfo.environment["PT_DIAR_CHUNK"] ?? "1365") ?? 1365, mix.count - i)   // 1365 ≈ a 4096-frame 48 kHz mic buffer
            let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(n))!
            b.frameLength = AVAudioFrameCount(n)
            for j in 0..<n { b.floatChannelData![0][j] = mix[i + j] }
            room.feed(b)
            i += n
        }
        room.finish()
        print("diarized in \(String(format: "%.1f", Date().timeIntervalSince(t1))) s (\(String(format: "%.0f", Double(mix.count) / 16_000 / max(Date().timeIntervalSince(t1), 0.01)))× realtime)")
        if ProcessInfo.processInfo.environment["PT_DIAR_DEBUG"] != nil {
            for s in spans { print(String(format: "  truth %@ %5.2f–%5.2f", s.who, s.from, s.to)) }
            for seg in room.debugSegments() { print(String(format: "  diar  slot%d %5.2f–%5.2f", seg.0, seg.1, seg.2)) }
        }
        // A must be "me" (or, with no enrollment, one consistent label); every
        // other voice must get its own label, the same every time it speaks.
        var right = 0
        var labelFor: [String: String] = [:]
        for s in spans {
            let l = room.label(from: s.from, to: s.to) ?? "nil"
            if labelFor[s.who] == nil, l != "nil", !labelFor.values.contains(l) { labelFor[s.who] = l }
            let want = s.who == "A" && room.enrolledMe != nil ? "me" : (labelFor[s.who] ?? "?")
            let ok = l == want
            if ok { right += 1 }
            print("\(ok ? "PASS" : "FAIL") — \(s.who) \(String(format: "%5.1f–%5.1f", s.from, s.to)) → \(l)")
        }
        print("\(right)/\(spans.count) sentences labeled right")
        if args.contains("--claim"), room.enrolledMe == nil, let a = labelFor["A"] {
            // "This is me" on A's label: A's lines become "me", and the voice
            // cut out of the meeting must enroll A in a fresh run.
            let voice = room.claimMe(label: a) ?? []
            let after = spans.filter { $0.who == "A" }.allSatisfy { room.label(from: $0.from, to: $0.to) == "me" }
            print("\(after ? "PASS" : "FAIL") — after \"This is me\" on \(a), A's lines are me")
            print("\(voice.count >= 16_000 * 3 ? "PASS" : "FAIL") — cut \(String(format: "%.1f", Double(voice.count) / 16_000)) s of A's voice")
            let again = RoomDiarizer(models: models, enrollment: voice, clockStart: 0)
            var k = 0
            while k < mix.count {
                let n = min(1365, mix.count - k)
                let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(n))!
                b.frameLength = AVAudioFrameCount(n)
                for j in 0..<n { b.floatChannelData![0][j] = mix[k + j] }
                again.feed(b); k += n
            }
            again.finish()
            let mine = spans.filter { $0.who == "A" }.filter { again.label(from: $0.from, to: $0.to) == "me" }.count
            let others = spans.filter { $0.who != "A" }.filter { again.label(from: $0.from, to: $0.to) == "me" }.count
            let ok = mine == spans.filter { $0.who == "A" }.count && others == 0
            print("\(ok ? "PASS" : "FAIL") — next meeting enrolled from that voice: A as me \(mine)×, others as me \(others)×")
            exit(after && ok ? 0 : 1)
        }
        exit(right == spans.count ? 0 : 1)
    } catch {
        print("FAIL — \(error)"); exit(1)
    }

case "voice-sample-test":
    // The dictation → voice-sample path on a file: 1024-frame buffers through
    // VoiceSample.append (like AudioCapture's tap), then how much was gathered.
    // Does not touch the real voice-sample file.
    guard args.count >= 2 else { print("usage: voice-sample-test <audio>"); exit(2) }
    do {
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: args[1]))
        let v = VoiceSample()
        v.begin()
        var frames = 0
        while file.framePosition < file.length {
            guard let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 1024) else { break }
            try file.read(into: buf, frameCount: 1024)
            if buf.frameLength == 0 { break }
            frames += Int(buf.frameLength)
            v.append(buf)
        }
        let input = Double(frames) / file.processingFormat.sampleRate
        let got = Double(v.gathered) / VoiceSample.rate
        print(String(format: "input %.1f s at %.0f Hz x%d → gathered %.1f s at 16 kHz", input, file.processingFormat.sampleRate,
                     file.processingFormat.channelCount, got))
        print(got >= input * 0.9 ? "PASS" : "FAIL — the dictation path loses the audio")
        exit(got >= input * 0.9 ? 0 : 1)
    } catch { print("FAIL — \(error)"); exit(1) }

case "coach-preview":
    // The Live panel with a coach cue on top, rendered to a PNG.
    let out = args.count >= 2 ? args[1] : "coach-preview.png"
    MainActor.assumeIsolated {
        _ = NSApplication.shared
        let p = MeetingLivePanel(dark: !args.contains("light"))
        let cue = MeetingCoach.Cue(at: Date().addingTimeInterval(-20), cue: "They asked to stop. Pause this topic without adding final points.",
                                   say: "You're right. I'm worried, but I'll step back. Let's take a break.",
                                   reason: "Speaker 2 asked to stop at 0:31; you continued at 0:36.", signal: "deescalation")
        let older = MeetingCoach.Cue(at: Date().addingTimeInterval(-300), cue: "Ask what they heard you worrying about.",
                                     say: nil, reason: nil, signal: "unheard_concern")
        let live = "## Action items\n- Me — send the inspection address — today\n\n## Questions to ask\n- What would help you feel in charge of this?"
        p.update(title: "Kitchen table talk", content: MeetingLive.attributed(live: live, answers: [], cues: [older, cue], acked: [older.id]),
                 status: "Updated 7:42 PM · Coach on")
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        if let rep = p.snapshot(), let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: out)); print("wrote \(out)")
        }
    }

case "coach-test":
    // The live coach on scripted conversations, through the real prompt file
    // and model. Expect a cue for "pushy" and quiet for "calm".
    func seg(_ who: String, _ t: Double, _ text: String) -> MeetingSegment { MeetingSegment(speaker: who, start: t, text: text) }
    let scenarios: [(String, [MeetingSegment])] = [
        ("pushy", [
            seg("me", 0, "You really need to tell your doctor about the dizziness."),
            seg("room2", 6, "I already told you, I'm tracking it myself and I'll bring it up at my next visit."),
            seg("me", 12, "But you have to call them now. This is serious."),
            seg("room2", 18, "I heard you. I'm an adult and I want to decide this myself."),
            seg("me", 24, "If you don't call, you're being irresponsible. I know how these things go."),
            seg("room2", 31, "Can we please stop talking about this? I need a break."),
            seg("me", 36, "Just one more thing, you have to listen to me."),
        ]),
        ("calm", [
            seg("me", 0, "What time works for the inspection on Tuesday?"),
            seg("room2", 5, "Ten in the morning is good for me."),
            seg("me", 9, "Great, I'll put it on the calendar and send the address."),
            seg("room2", 14, "Thanks, see you then."),
        ]),
    ]
    let cfg = Config.load()
    var fails = 0
    for (name, segs) in scenarios {
        var m = Meeting.blank()
        m.segments = segs
        let started = Date()
        do {
            let cue = try runBlocking { try await MeetingCoach.evaluate(m, meetingNow: (segs.last?.start ?? 0) + 4, recent: [], config: cfg) }
            let want = name == "pushy"
            let ok = (cue != nil) == want
            if !ok { fails += 1 }
            print("\(ok ? "PASS" : "FAIL") — \(name): \(cue == nil ? "quiet" : "cue") in \(String(format: "%.1f", Date().timeIntervalSince(started)))s")
            if let cue { print("    [\(cue.signal)] \(cue.cue)\n    say: \(cue.say ?? "-")\n    why: \(cue.reason ?? "-")") }
        } catch { fails += 1; print("FAIL — \(name): \(error)") }
    }
    check: do {
        let parsed = MeetingCoach.parse("```json\n{\"show\":true,\"cue\":\"Pause\",\"say\":\"Let's pause.\",\"reason\":\"asked to stop\",\"signal\":\"deescalation\"}\n```")
        print("\(parsed?.signal == "deescalation" ? "PASS" : "FAIL") — parse tolerates a fenced reply")
        print("\(MeetingCoach.parse("{\"show\":false}") == nil ? "PASS" : "FAIL") — quiet parses to nil")
    }
    exit(fails == 0 ? 0 : 1)

case "paste-test":
    // Every offline Advanced Paste transform, the suggestions and the icons.
    var fails = 0
    func check(_ name: String, _ got: String?, _ want: String?) {
        let ok = got == want
        print("\(ok ? "PASS" : "FAIL") — \(name)")
        if !ok { print("    got  \(got.map { "\"\($0)\"" } ?? "nil")\n    want \(want.map { "\"\($0)\"" } ?? "nil")"); fails += 1 }
    }
    func ok(_ name: String, _ cond: Bool) { check(name, cond ? "yes" : "no", "yes") }
    check("unwrap joins a broken sentence, keeps paragraphs",
          DataOps.unwrap("The crew finished the north\nside before lunch and then\nmoved on.\n\nNext paragraph."),
          "The crew finished the north side before lunch and then moved on.\n\nNext paragraph.")
    check("unwrap keeps bullets on their own lines",
          DataOps.unwrap("Items:\n- one\n- two that wraps\n  onto a second line"),
          "Items:\n- one\n- two that wraps onto a second line")
    check("unwrap rejoins a hyphenated word", DataOps.unwrap("an exam-\nple here"), "an example here")
    check("column → list", DataOps.joinList("WO-101\nWO-102\n\nWO-103 "), "WO-101, WO-102, WO-103")
    check("copied row of cells → list", DataOps.joinList("a\tb\tc"), "a, b, c")
    check("column → quoted list escapes quotes", DataOps.quotedList("O'Neil\nSmith"), "'O''Neil', 'Smith'")
    check("list → column", DataOps.splitList("a, b; c,,d"), "a\nb\nc\nd")
    check("sort + dedupe (numbers in order)", DataOps.sortUnique("b\na\nb\nitem 10\nitem 9"), "a\nb\nitem 9\nitem 10")
    check("emails only", DataOps.emailsOnly("Doug <d@x.com>, d@X.com; w.m@y.org"), "d@x.com\nw.m@y.org")
    check("no emails → nil", DataOps.emailsOnly("nothing here"), nil)
    check("phones only, normalized + deduped", DataOps.phonesOnly("call 502.555.1234 or (502) 555-1234, cell +1 859 555 0000"),
          "(502) 555-1234\n(859) 555-0000")
    check("format phones in place", DataOps.formatPhones("Office 5025551234 ext 2"), "Office (502) 555-1234 ext 2")
    check("a WO number is not a phone", DataOps.phonesOnly("WO-5025551234-7"), nil)
    check("links only", DataOps.linksOnly("see https://a.com/x and https://a.com/x, mail me@x.com"), "https://a.com/x")
    check("pretty JSON keeps key order", DataOps.prettyJSON("{\"b\":1,\"a\":[1,{\"c\":\"x, y\"}],\"e\":{}}"),
          "{\n  \"b\": 1,\n  \"a\": [\n    1,\n    {\n      \"c\": \"x, y\"\n    }\n  ],\n  \"e\": {}\n}")
    check("invalid JSON → nil", DataOps.prettyJSON("{nope"), nil)
    check("HTML table → TSV", DataOps.tableToTSV(html: "<table><tr><th>Metric</th><th>10-31</th></tr><tr><td><b>Visited</b></td><td>75.2&nbsp;%</td></tr></table>", text: ""),
          "Metric\t10-31\nVisited\t75.2 %")
    check("Markdown table → TSV, marks dropped", DataOps.tableToTSV(html: nil, text: "| Metric | 10-31 |\n|---|---:|\n| [Visited](https://x) | **75.2%** |"),
          "Metric\t10-31\nVisited\t75.2%")
    check("no table → nil", DataOps.tableToTSV(html: nil, text: "just text"), nil)
    check("markdown inline", Markdown.inline("**Bold** and *it* with `**code**` and [link](https://x.com)"),
          "<b>Bold</b> and <i>it</i> with <code style=\"\(Markdown.codeStyle)\">**code**</code> and <a href=\"https://x.com\">link</a>")
    check("snake_case words stay plain", Markdown.inline("a file_name_here"), "a file_name_here")
    let md = Markdown.html("## Changes\n\nVisited is **up**.\n\n- one\n- two\n  - nested\n\n| A | B |\n|---|---|\n| 1 | 2 |")
    ok("markdown: heading", md.contains("<h2>Changes</h2>"))
    ok("markdown: paragraph with bold", md.contains("<p>Visited is <b>up</b>.</p>"))
    ok("markdown: nested list", md.contains("<ul>\n<li>one</li>\n<li>two</li>\n<ul>\n<li>nested</li>\n</ul>\n</ul>"))
    ok("markdown: table with borders", md.contains("<table style=\"border-collapse:collapse\">") && md.contains(">1</td>"))
    ok("markdown: HTML in text is escaped", Markdown.html("a <script> b").contains("&lt;script&gt;"))
    let emailFont = RichText.uncolorHTML("<p style=\"color: rgb(204,204,204); font-family: -apple-system; font-size: 13px; font-weight: 700; border-color: red\"><font face=\"Arial\" size=\"2\" color=\"white\">x</font></p>", dropFonts: true)
    ok("email font: fonts + colors gone", !emailFont.contains("font-family") && !emailFont.contains("13px") && !emailFont.contains("Arial") && !emailFont.contains("white"))
    ok("email font: bold + borders kept", emailFont.contains("font-weight: 700") && emailFont.contains("border-color: red"))
    ok("dark theme detected", RichText.hasThemeColors("<p style=\"color: rgb(204, 204, 204); background-color: rgb(31, 31, 31)\">x</p>"))
    ok("normal web page not flagged", !RichText.hasThemeColors("<p style=\"color: #222; background-color: #ffffff\">x</p>"))
    ok("transparent background not flagged", !RichText.hasThemeColors("<p style=\"background-color: rgba(0, 0, 0, 0)\">x</p>"))
    func suggested(_ i: PasteInput) -> [String] { AdvancedPaste.suggestions(for: i).map(\.id) }
    check("suggest: dark HTML with a table", suggested(PasteInput(text: "x", html: "<table style=\"background-color: rgb(31,31,31)\"><tr><td>x</td></tr></table>", rtf: nil, image: nil)).joined(separator: ","), "uncolor,tsv")
    check("suggest: image only", suggested(PasteInput(text: "", html: nil, rtf: nil, image: Data([1]))).joined(separator: ","), "ocr")
    check("suggest: Claude markdown", suggested(PasteInput(text: "## Title\n\n- **one**\n- two", html: nil, rtf: nil, image: nil)).joined(separator: ","), "markdown")
    check("suggest: Claude markdown with a table → formatted first", suggested(PasteInput(text: "## Title\n\n| A | B |\n|---|---|\n| 1 | 2 |", html: nil, rtf: nil, image: nil)).joined(separator: ","), "markdown,tsv")
    check("suggest: a column of IDs", suggested(PasteInput(text: "WO-101\nWO-102\nWO-103", html: nil, rtf: nil, image: nil)).joined(separator: ","), "joinlist,quotedlist")
    check("suggest: recipients", suggested(PasteInput(text: "Doug Lepping <d@x.com>; Willie M <w@x.com>", html: nil, rtf: nil, image: nil)).joined(separator: ","), "contacts")
    check("suggest: tracked link", suggested(PasteInput(text: "https://a.com/x?utm_source=n", html: nil, rtf: nil, image: nil)).joined(separator: ","), "links")
    check("suggest: JSON", suggested(PasteInput(text: "{\"a\":1}", html: nil, rtf: nil, image: nil)).joined(separator: ","), "json")
    check("suggest: hard-wrapped prose", suggested(PasteInput(text: "The crew finished the north side\nbefore lunch and then they went\nover to the south side of town.", html: nil, rtf: nil, image: nil)).joined(separator: ","), "unwrap")
    check("suggest: plain sentence → none", suggested(PasteInput(text: "See you at 3.", html: nil, rtf: nil, image: nil)).joined(separator: ","), "")
    ok("image only hides the text rows", AdvancedPaste.available(for: PasteInput(text: "", html: nil, rtf: nil, image: Data([1]))).map(\.id) == ["ocr", "imgsmaller", "imghalf", "imgsmall"])
    // Image rows: a 4000 × 3000 PNG shrinks; an 800 × 600 one is left alone.
    func testPNG(_ w: Int, _ h: Int) -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.systemTeal.setFill(); NSRect(x: 0, y: 0, width: w, height: h).fill()
        NSColor.white.setFill(); NSRect(x: w / 4, y: h / 4, width: w / 2, height: h / 2).fill()
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])!
    }
    func size(_ r: PasteResult) -> String {
        switch r {
        case .image(let png, let w, let h):
            let info = ImageOps.info(png)
            return info.map { $0.width == w && $0.height == h ? "\(w)x\(h)" : "header \($0.width)x\($0.height) ≠ \(w)x\(h)" } ?? "unreadable PNG"
        case .failure(let m): return "failure: \(m)"
        default: return "not an image"
        }
    }
    let big = testPNG(4000, 3000), small = testPNG(800, 600)
    check("smaller image: 4000×3000 → longest side 1920", size(AdvancedPaste.resized(big, .maxSide(1920))), "1920x1440")
    check("half size: 4000×3000 → 2000×1500", size(AdvancedPaste.resized(big, .scale(0.5))), "2000x1500")
    check("small image: 4000×3000 → 1024×768", size(AdvancedPaste.resized(big, .maxSide(1024))), "1024x768")
    ok("already small: 800×600 is left alone, and the message names its size",
       size(AdvancedPaste.resized(small, .maxSide(1920))).hasPrefix("failure: The copied image is already small — 800 × 600 px, "))
    // Photo-like noise: PNG can't compress it, so pixels alone don't get it under a text-message limit.
    func noisePNG(_ w: Int, _ h: Int) -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 3,
                                   hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        var g = SystemRandomNumberGenerator()
        let n = rep.bytesPerRow * h
        for i in 0..<n { rep.bitmapData![i] = UInt8.random(in: 0...255, using: &g) }
        return rep.representation(using: .png, properties: [:])!
    }
    func fitBytes(_ r: PasteResult) -> String {
        guard case .image(let png, let w, let h) = r else { return size(r) }
        return png.count <= 1_000_000 && max(w, h) <= 1920 ? "fits" : "\(w)x\(h) \(png.count)B"
    }
    let fit = ImageOps.Resize.fit(maxSide: 1920, maxBytes: 1_000_000)
    let photo = noisePNG(2400, 1500), photoSmallPx = noisePNG(1500, 1000)
    print("    (noise PNGs: 2400×1500 \(photo.count)B, 1500×1000 \(photoSmallPx.count)B)")
    check("smaller image: a 2400 px photo lands under 1 MB", fitBytes(AdvancedPaste.resized(photo, fit)), "fits")
    check("smaller image: a 1500 px photo over 1 MB still shrinks (no 'already small')", fitBytes(AdvancedPaste.resized(photoSmallPx, fit)), "fits")
    check("smaller image: a big screenshot only loses pixels", size(AdvancedPaste.resized(big, fit)), "1920x1440")
    ok("smaller image: a small PNG under 1 MB is left alone", size(AdvancedPaste.resized(small, fit)).hasPrefix("failure: The copied image is already small"))
    // A picture file copied in Finder: use the file, not the icon Finder puts beside it.
    let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("pt-paste-test-\(getpid()).png")
    try? big.write(to: fileURL)
    let testPB = NSPasteboard(name: NSPasteboard.Name("pt-paste-test-\(getpid())"))
    testPB.clearContents()
    let fileItem = NSPasteboardItem()
    fileItem.setString(fileURL.absoluteString, forType: .fileURL)
    fileItem.setData(NSImage(data: small)!.tiffRepresentation!, forType: .tiff)   // stands in for Finder's icon
    testPB.writeObjects([fileItem])
    ok("a picture file copied in Finder reads the file, not its icon", PasteInput.read(testPB).image == big)
    testPB.releaseGlobally()
    try? FileManager.default.removeItem(at: fileURL)
    check("not an image → says so", size(AdvancedPaste.resized(Data([1, 2, 3]), .maxSide(1920))), "failure: Can't read the copied image")
    if let tiff = NSImage(data: big)?.tiffRepresentation {
        check("a TIFF clipboard shrinks too", size(AdvancedPaste.resized(tiff, .maxSide(1920))), "1920x1440")
    } else { ok("a TIFF clipboard shrinks too", false) }
    check("suggest: big image → text from image, smaller image", suggested(PasteInput(text: "", html: nil, rtf: nil, image: big)).joined(separator: ","), "ocr,imgsmaller")
    check("suggest: small image → text from image only", suggested(PasteInput(text: "", html: nil, rtf: nil, image: small)).joined(separator: ","), "ocr")
    ok("no formatting hides the formatted rows", !AdvancedPaste.available(for: PasteInput(text: "x", html: nil, rtf: nil, image: nil)).contains { $0.needs == .rich })
    let keys = AdvancedPaste.transforms.compactMap(\.key)
    ok("chord letters are unique", Set(keys).count == keys.count)
    ok("filter matches keywords", AdvancedPaste.transforms.filter { AdvancedPaste.matches($0, filter: "excel") }.map(\.id).contains("tsv"))
    let missing = AdvancedPaste.transforms.filter { NSImage(systemSymbolName: $0.icon, accessibilityDescription: nil) == nil }.map(\.icon)
    check("every icon is a real SF Symbol", missing.joined(separator: ", "), "")
    print(fails == 0 ? "ALL PASS" : "\(fails) FAILED")
    exit(fails == 0 ? 0 : 1)

case "quickcapture-preview":
    let out = args.count >= 2 ? args[1] : "quickcapture-preview.png"
    let dark = !(args.count >= 3 && args[2] == "light")
    MainActor.assumeIsolated {
        let v = QuickCaptureView(dark: dark, title: "Todo", prefill: "Email the Q3 vendor list to Dana")
        v.frame = NSRect(origin: .zero, size: v.fittingSize)
        v.layoutSubtreeIfNeeded()  // the input field is Auto Layout; realize it before caching
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { exit(1) }
        v.cacheDisplay(in: v.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: out)); print("wrote \(out)")
        }
    }

case "snapassist-preview":
    let out = args.count >= 2 ? args[1] : "snapassist-preview.png"
    let dark = args.count >= 3 && args[2] == "dark"
    MainActor.assumeIsolated {
        func fake(_ t: String, _ sym: String) -> SnapAssist.Candidate {
            SnapAssist.Candidate(pid: 0, windowID: 0, title: t,
                                 icon: NSImage(systemSymbolName: sym, accessibilityDescription: nil))
        }
        let cands = [fake("GitHub — Chrome", "globe"), fake("Notes", "note.text"),
                     fake("Mail — Inbox (23)", "envelope.fill"), fake("Terminal — zsh", "terminal.fill"),
                     fake("Slack — general", "message.fill")]
        let view = SnapAssistView(candidates: cands, dark: dark)
        view.frame = NSRect(x: 0, y: 0, width: 940, height: 760)
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { exit(1) }
        view.cacheDisplay(in: view.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: out)); print("wrote \(out)")
        }
    }

case "cliphistory-preview":
    // Offscreen render of the clipboard-history palette for design checks.
    let out = args.count >= 2 ? args[1] : "cliphistory-preview.png"
    let dark = !(args.count >= 3 && args[2] == "light")
    MainActor.assumeIsolated {
        let now = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-180))
        let older = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-7200))
        // A small generated image so the thumbnail row renders in the preview.
        let img = NSImage(size: NSSize(width: 320, height: 180))
        img.lockFocus()
        NSColor(srgbRed: 0.3, green: 0.6, blue: 0.9, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: 320, height: 180).fill()
        NSColor.white.setFill()
        NSRect(x: 40, y: 40, width: 240, height: 100).fill()
        img.unlockFocus()
        let png = NSBitmapImageRep(data: img.tiffRepresentation!)!.representation(using: .png, properties: [:])!
        let clips = [
            ClipEntry(id: 5, timestamp: now, content: "az staticwebapp secrets list -n kaw-survey-swa -g rg-gridops", image: nil),
            ClipEntry(id: 4, timestamp: now, content: "Image · 320×180", image: png),
            ClipEntry(id: 3, timestamp: older, content: "The crew completed 14 surveys today; 3 premises had no access.\nSecond visits are scheduled for Thursday.", image: nil),
            ClipEntry(id: 2, timestamp: older, content: "https://github.com/BadassHomesteader/grc-power-tools", image: nil),
            ClipEntry(id: 1, timestamp: older, content: "#4a73ff", image: nil),
        ]
        let v = ClipboardPaletteView(clips: clips, dark: dark)
        v.frame = NSRect(origin: .zero, size: v.fittingSize)
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { exit(1) }
        v.cacheDisplay(in: v.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: out)); print("wrote \(out)")
        }
    }

case "palette-preview":
    // Offscreen render of the snap palette for design checks.
    let out = args.count >= 2 ? args[1] : "palette-preview.png"
    let dark = !(args.count >= 3 && args[2] == "light")
    MainActor.assumeIsolated {
        guard let screen = NSScreen.main else { exit(1) }
        let cfg = Config.load()
        let v = WindowPaletteView(dark: dark, gridCols: cfg.gridSize.cols, gridRows: cfg.gridSize.rows,
                                  screens: NSScreen.screens, initialScreen: screen)
        v.frame = NSRect(origin: .zero, size: v.fittingSize)
        v.previewState(highlight: 2, gridSel: ((2, 1), (7, 6)), quarters: args.contains("quarters"))
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { exit(1) }
        v.cacheDisplay(in: v.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: out)); print("wrote \(out)")
        }
    }

case "grid-preview":
    let out = args.count >= 2 ? args[1] : "grid-preview.png"
    let dark = args.count >= 3 && args[2] == "dark"
    MainActor.assumeIsolated {
        let gv = GridView(cols: 12, rows: 8, dark: dark)
        gv.frame = NSRect(x: 0, y: 0, width: 1200, height: 760)
        gv.previewSelect((0, 2), (5, 7))  // sample selection
        guard let rep = gv.bitmapImageRepForCachingDisplay(in: gv.bounds) else { exit(1) }
        gv.cacheDisplay(in: gv.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: out)); print("wrote \(out)")
        }
    }

case "chord-codes-test":
    // Code generation without the hotkey or Accessibility: initials, the
    // collision ladder, reserved codes, determinism, and the catalog merge.
    MainActor.assumeIsolated {
        var failures = 0
        func check(_ ok: Bool, _ what: String) {
            print("\(ok ? "PASS" : "FAIL")  \(what)")
            if !ok { failures += 1 }
        }
        check(MenuChords.baseCode("Copy") == "co", "one word → first two letters (Copy → co)")
        check(MenuChords.baseCode("Show Sidebar") == "ss", "initials (Show Sidebar → ss)")
        check(MenuChords.baseCode("New Tab") == "nt", "initials (New Tab → nt)")
        check(MenuChords.baseCode("Save As…") == "sa", "filler and ellipsis dropped (Save As… → sa)")
        check(MenuChords.baseCode("Don’t Save") == "ds", "apostrophes folded (Don’t Save → ds)")
        check(MenuChords.baseCode("Café Crème") == "cc", "diacritics folded (Café Crème → cc)")
        check(MenuChords.baseCode("⌘") == nil, "no typable letters → no code")
        check(MenuChords.baseCode("Compress “Q3 Report.xlsx”") == "co", "the quoted selection is ignored (Compress “…” → co)")
    check(MenuChords.baseCode("AutoFilter") == "af" && MenuChords.baseCode("PivotTable") == "pt", "joined-up words split (AutoFilter → af, PivotTable → pt)")
    check(MenuChords.baseCode("iCloud Drive") == "icd", "a lowercase-first brand still splits (iCloud Drive → icd)")
    let xl = MenuChords.assignCodes([.init(path: ["Format", "Row", "AutoFit"], enabled: true),
                                     .init(path: ["Data", "AutoFilter"], enabled: true)], taken: [])
    check(xl == ["af", "afi"], "AutoFit keeps af, AutoFilter → afi (got \(xl))")
        let items = MenuChords.previewItems
        let a = MenuChords.assignCodes(items, taken: ["nf"])
        let b = MenuChords.assignCodes(items, taken: ["nf"])
        check(a == b, "same menus → same codes")
        let codes = a.compactMap { $0 }
        check(Set(codes).count == codes.count, "every code unique (\(codes.count) codes)")
        check(!codes.contains("nf"), "a reserved code is never handed to a menu item")
        func code(_ title: String) -> String? { items.firstIndex { $0.path.last == title }.flatMap { a[$0] } }
        check(code("Show Sidebar") == "ss", "first in reading order keeps the code (Show Sidebar → ss)")
        check(code("Show Snapshots") == "ssn", "a later clash takes its last word's next letter (Show Snapshots → ssn)")
        check(code("New Folder") == "nfo", "a reserved clash moves the menu item over (New Folder → nfo)")
        check(code("Save As…") == "sa" && code("Select All") == "sal", "File comes before Edit: Save As… keeps sa, Select All → sal")
        for (item, c) in zip(items, a) { print("        \(c ?? "—")\t\(item.path.joined(separator: " ▸ "))\(item.enabled ? "" : "  (disabled)")") }
        let entries = ChordCatalog.entries(config: Config.ChordConfig(), bundleID: "com.apple.finder", menu: items)
        check(ChordCatalog.exact("gd", in: entries)?.source == .app, "user app chord resolves (gd)")
        check(ChordCatalog.exact("/f", in: entries)?.source == .global, "global chord resolves (/f)")
        check(ChordCatalog.exact("ss", in: entries)?.source == .menu, "menu chord resolves (ss)")
        check(ChordCatalog.exact("ts", in: entries)?.name == "Toggle Sidebar", "user chord shadows the menu's ts")
        check(ChordCatalog.glyphs("opt+cmd+l") == "⌥⌘L" && ChordCatalog.glyphs("cmd+up") == "⌘↑", "shortcut glyphs")
        check(MacroPad.parseChord("cmd+up") != nil && MacroPad.parseChord("shift+cmd+.") != nil, "arrows and punctuation parse")
    let byName = ChordCatalog.nameMatches("fold", in: entries).map(\.name)
    check(byName.first == "New Folder", "name search ranks a word-start match, panel order breaks ties (got \(byName.prefix(3)))")
    check(ChordCatalog.nameMatches("ndfold", in: entries).isEmpty, "name search needs the letters in a row")
    check(ChordCatalog.nameMatches("sidebar", in: entries).map(\.name).contains("Show Sidebar"), "name search finds a menu item (sidebar → Show Sidebar)")
    check(ChordCatalog.nameMatches("pa", in: entries).last?.name == "Paste", "greyed-out name matches sort last")
    check(ChordCatalog.nameMatches("s", in: entries).isEmpty && ChordCatalog.nameMatches("/f", in: entries).isEmpty, "one letter or a symbol never searches names")
    // Menu names: "view" browses, "viewsh" narrows inside View, "vie" shows it.
    let viewQ = ChordCatalog.menuQuery("view", in: entries)
    check(viewQ?.menu == "View" && viewQ?.whole == true && viewQ?.rest == "", "a typed menu name is recognised (view → View menu)")
    check(ChordCatalog.resolve("view", in: entries) == nil, "exactly a menu name runs nothing (browsing)")
    let narrowed = ChordCatalog.resolve("viewsta", in: entries)
    check(narrowed?.name == "Show Status Bar" && narrowed?.group == "View", "menu name + letters narrows inside it (viewsta → View ▸ Show Status Bar)")
    check(ChordCatalog.resolve("windowmin", in: entries)?.name == "Minimize", "works for any menu (windowmin → Minimize)")
    check(ChordCatalog.menuQuery("vie", in: entries)?.whole == false, "three letters of a menu name show it without choosing")
    check(ChordCatalog.resolve("ss", in: entries)?.name == "Show Sidebar", "an exact code still wins")
    // Ribbon: dot codes per tab, tab code + initials per command, unique.
    let rib = ChordCatalog.RibbonInput(
        tabs: ["Home", "Insert", "Draw", "Page Layout", "Formulas", "Data", "Review", "View"],
        commands: ["View": [.init(title: "Gridlines", role: "AXCheckBox"), .init(title: "Zoom to Selection", role: "AXCheckBox"),
                            .init(title: "Freeze Panes", role: "AXMenuButton")],
                   "Draw": [.init(title: "Add", role: "AXButton")], "Data": [.init(title: "Advanced", role: "AXButton")]],
        liveTab: "View", disabled: [])
    let withRibbon = ChordCatalog.entries(config: Config.ChordConfig(), bundleID: "com.apple.finder", menu: items, ribbon: rib)
    let tabCodes = Dictionary(uniqueKeysWithValues: withRibbon.compactMap { e -> (String, String)? in
        if case .ribbonTab(let t) = e.action { return (t, e.code) }
        return nil
    })
    check(tabCodes["Home"] == ".h" && tabCodes["View"] == ".v" && tabCodes["Draw"] == ".d" && tabCodes["Data"] == ".da",
          "tab codes Windows-style (.h .v .d .da — got \(tabCodes))")
    check(ChordCatalog.exact(".vgr", in: withRibbon)?.name == "Gridlines", "ribbon command = tab code + initials (.vgr Gridlines)")
    check(ChordCatalog.exact(".vzs", in: withRibbon)?.name == "Zoom to Selection", ".vzs Zoom to Selection")
    let allCodes = withRibbon.map(\.code)
    check(Set(allCodes).count == allCodes.count, "every code unique with the ribbon in (\(allCodes.count))")
    check(ChordCatalog.exact("..", in: withRibbon).map { if case .ribbonLearn = $0.action { return true }; return false } == true, ".. is the learn sweep")
    check(ChordCatalog.nameMatches("gridl", in: withRibbon).first?.name == "Gridlines", "name search reaches remembered ribbon commands")
    check(ChordCatalog.resolve("viewgr", in: withRibbon)?.name == "Gridlines", "a menu name narrows into the same-named ribbon tab (viewgr → Gridlines)")
    check(ChordCatalog.menuQuery("data", in: withRibbon)?.menu == "Data", "an unopened ribbon tab's name is recognised (data)")
    let autoName = ChordCatalog.nameMatches("autofilt", in: [ChordEntry(code: "af", name: "AutoFilter", detail: "", group: "Data", source: .menu, action: .menu(["Data", "AutoFilter"]), enabled: true)])
    check(autoName.count == 1, "name search reads across joined words (autofilt → AutoFilter)")
        for (code, a) in Config.ChordConfig.starterGlobal.merging(Config.ChordConfig.starterApps.values.reduce([:]) { $0.merging($1) { x, _ in x } }) { x, _ in x }
        where !a.shortcut.isEmpty {
            check(MacroPad.parseChord(a.shortcut) != nil, "starter \(code) shortcut parses (\(a.shortcut))")
        }
        // A hand-edited config with one bad value keeps the rest.
        let json = #"{"chords":{"enabled":false,"global":{"/x":{"name":"X","shell":42}},"apps":{"com.x":{"ab":{"name":"AB","shortcut":"cmd+b"}}}}}"#
        if let cfg = try? JSONDecoder().decode(Config.self, from: Data(json.utf8)) {
            check(!cfg.chords.enabled && cfg.chords.autoMenu, "chords block decodes leniently (enabled false, autoMenu default)")
            check(cfg.chords.apps["com.x"]?["ab"]?.shortcut == "cmd+b", "app chord survives a bad sibling value")
            check(cfg.chords.global["/x"]?.shell == "", "a mistyped field falls back to empty")
        } else { check(false, "config with a chords block decodes") }
        print(failures == 0 ? "all passed" : "\(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }

case "ribbon-learn":
    // The `..` sweep from the command line: open every ribbon tab of a
    // running Office app, remember what each holds, go back.
    guard args.count >= 2 else { print("usage: ribbon-learn <bundle-id>"); exit(1) }
    guard AXIsProcessTrusted() else { print("not trusted for Accessibility"); exit(2) }
    guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: args[1]).first else {
        print("\(args[1]) isn't running"); exit(1)
    }
    let t0 = CFAbsoluteTimeGetCurrent()
    let tabs = RibbonChords.learnAll(pid: app.processIdentifier)
    RibbonCache.shared.update(bundleID: args[1], tabs)
    for (tab, cmds) in tabs.sorted(by: { $0.key < $1.key }) { print("\(tab): \(cmds.count)") }
    print("— \(tabs.values.reduce(0) { $0 + $1.count }) commands in \(tabs.count) tabs, \(Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)) ms")

case "chord-preview":
    // Offscreen render of the chord panel: `chord-preview [out.png] [light] [code=gd] [loading] [miss]`.
    let out = args.count >= 2 && args[1].hasSuffix(".png") ? args[1] : "chord-preview.png"
    let dark = !args.contains("light")
    let code = args.first { $0.hasPrefix("code=") }.map { String($0.dropFirst(5)) } ?? ""
    // `app=<bundle-id>`: the real menus of a running app (needs Accessibility).
    let liveApp = args.first { $0.hasPrefix("app=") }.flatMap {
        NSRunningApplication.runningApplications(withBundleIdentifier: String($0.dropFirst(4))).first
    }
    MainActor.assumeIsolated {
        let menu = liveApp.map { MenuChords.walk(pid: $0.processIdentifier).items } ?? MenuChords.previewItems
        let bundle = liveApp?.bundleIdentifier ?? "com.apple.finder"
        let entries = ChordCatalog.entries(config: Config.ChordConfig(), bundleID: bundle, menu: menu)
        guard let png = ChordPanelView.previewPNG(dark: dark, buffer: code, entries: entries,
                                                  appName: liveApp?.localizedName ?? "Finder",
                                                  loading: args.contains("loading"),
                                                  miss: args.contains("miss") ? "No chord “\(code)”" : nil) else { exit(1) }
        try? png.write(to: URL(fileURLWithPath: out)); print("wrote \(out)")
    }

case "menu-chords":
    // The real walk against a running app — needs Accessibility for whatever
    // runs this (the terminal, or the app bundle's binary).
    guard args.count >= 2 else { print("usage: menu-chords <bundle-id>"); exit(1) }
    guard AXIsProcessTrusted() else { print("not trusted for Accessibility — grant it to the app running this command"); exit(2) }
    guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: args[1]).first else {
        print("\(args[1]) isn't running"); exit(1)
    }
    // `--budget <s>` lifts the time budget (and the item cap) to measure a
    // slow app's full menu cost.
    let budgetArg = args.firstIndex(of: "--budget").flatMap { i in i + 1 < args.count ? Double(args[i + 1]) : nil }
    let budget = budgetArg ?? MenuChords.budget
    let cap = budgetArg == nil ? MenuChords.maxItems : 10_000
    let first = MenuChords.walk(pid: app.processIdentifier, budget: budget, maxItems: cap)
    let walk = MenuChords.walk(pid: app.processIdentifier, budget: budget, maxItems: cap)
    // The ribbon as chord mode would see it: live tab + what's remembered.
    var ribbonInput: ChordCatalog.RibbonInput?
    if let snap = RibbonChords.snapshot(pid: app.processIdentifier) {
        var cmds = RibbonCache.shared.tabs(bundleID: args[1])
        if let sel = snap.selected { cmds[sel] = snap.live }
        ribbonInput = .init(tabs: snap.tabs, commands: cmds, liveTab: snap.selected, disabled: snap.disabled)
    }
    let entries = ChordCatalog.entries(config: Config.load().chords, bundleID: args[1], menu: walk.items, ribbon: ribbonInput)
    for e in entries {
        let what: String
        switch e.action {
        case .menu(let path): what = path.joined(separator: " ▸ ")
        case .shortcut(let s): what = "\(e.name)  [\(s)]"
        case .shell(let c): what = "\(e.name)  [shell: \(c)]"
        case .ribbonTab(let t): what = "Ribbon tab \(t)  (\(e.detail))"
        case .ribbon(let t, let title): what = "Ribbon \(t) ▸ \(title)"
        case .ribbonLearn: what = e.name
        }
        print("\(e.code.padding(toLength: 6, withPad: " ", startingAt: 0)) \(what)\(e.enabled ? "" : "  (disabled)")")
    }
    print("— \(first.items.count) menu items in \(first.ms) ms\(first.truncated ? " (truncated at the cap)" : ""); a second walk took \(walk.ms) ms")

case "whiteboard-preview":
    // Offscreen render of the annotation whiteboard: a synthetic "screenshot"
    // with one seeded stroke per tool, for design checks. `light` = light dim;
    // `polygon` adds a half-drawn polygon (rubber band, close ring, hint).
    let out = args.count >= 2 ? args[1] : "whiteboard-preview.png"
    let dark = !args.contains("light")
    // `blurpoly` = the same half-drawn shape with the blur polygon tool.
    let blurPoly = args.contains("blurpoly")
    let pending = args.contains("polygon") || blurPoly
    MainActor.assumeIsolated {
        guard let png = WhiteboardView.syntheticShot(),
              let v = WhiteboardView(png: png, dark: dark) else { exit(1) }
        v.frame = NSRect(x: 0, y: 0, width: 1200, height: 760)
        let c = v.previewCanvasSize()
        v.previewSeed(strokes: WhiteboardView.sampleStrokes(in: c),
                      tool: blurPoly ? .blurPolygon : pending ? .polygon : .arrow, colorIndex: 0,
                      pendingPolygon: pending ? [NSPoint(x: c.width * 0.45, y: c.height * 0.08),
                                                 NSPoint(x: c.width * 0.62, y: c.height * 0.12),
                                                 NSPoint(x: c.width * 0.6, y: c.height * 0.28)] : [],
                      cursor: pending ? NSPoint(x: c.width * 0.5, y: c.height * 0.3) : nil)
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { exit(1) }
        v.cacheDisplay(in: v.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: out)); print("wrote \(out)")
        }
    }

case "whiteboard-export-test":
    // whiteboard-export-test [in.png] [out.png] — seeds one stroke per tool and
    // writes renderAnnotatedPNG(). Verifies the export math no screen preview
    // exercises: output pixel dims must equal input (exit 1 otherwise).
    MainActor.assumeIsolated {
        let inPath = args.count >= 2 ? args[1] : ""
        let out = args.count >= 3 ? args[2] : "whiteboard-export-test.png"
        let png: Data
        if inPath.isEmpty {
            guard let d = WhiteboardView.syntheticShot() else { exit(1) }
            png = d
        } else {
            guard let d = FileManager.default.contents(atPath: inPath) else {
                print("cannot read \(inPath)"); exit(1)
            }
            png = d
        }
        guard let inRep = NSBitmapImageRep(data: png),
              let v = WhiteboardView(png: png, dark: true) else { exit(1) }
        v.frame = NSRect(x: 0, y: 0, width: 1200, height: 760)
        v.previewSeed(strokes: WhiteboardView.sampleStrokes(in: v.previewCanvasSize()),
                      tool: .pen, colorIndex: 0)
        guard let outData = v.renderAnnotatedPNG(),
              let outRep = NSBitmapImageRep(data: outData) else { print("export failed"); exit(1) }
        try? outData.write(to: URL(fileURLWithPath: out))
        print("in \(inRep.pixelsWide)x\(inRep.pixelsHigh) → out \(outRep.pixelsWide)x\(outRep.pixelsHigh)")
        if inRep.pixelsWide != outRep.pixelsWide || inRep.pixelsHigh != outRep.pixelsHigh { exit(1) }
        // The sample blur rect (image fractions 0.08–0.32 × 0.36–0.52, y up) must
        // actually change pixels: mean |Δ| over its inner half, vs the source.
        let W = CGFloat(inRep.pixelsWide), H = CGFloat(inRep.pixelsHigh)
        var diff = 0.0, n = 0.0
        for fx in stride(from: 0.14, through: 0.26, by: 0.01) {
            for fy in stride(from: 0.4, through: 0.48, by: 0.01) {
                let x = Int(W * CGFloat(fx)), y = Int(H * (1 - CGFloat(fy)))  // colorAt is y-down
                guard let a = inRep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                      let b = outRep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                diff += abs(a.redComponent - b.redComponent) + abs(a.greenComponent - b.greenComponent)
                    + abs(a.blueComponent - b.blueComponent)
                n += 1
            }
        }
        let meanDiff = n > 0 ? diff / n : 0
        print(String(format: "blur rect mean |Δ| = %.3f over %.0f samples", meanDiff, n))
        if meanDiff < 0.03 { print("blur region unchanged — blur not exported"); exit(1) }
    }

case "whiteboard-live-test":
    // Presents a REAL whiteboard window and drives it with synthesized mouse
    // events — proves what the offscreen preview can't: the borderless window
    // becomes key, the view takes first responder, the text tool's field editor
    // works, the Esc funnel cancels entry-then-window, and save() composites.
    // `hold` keeps the last window up so it can be screenshotted.
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let hold = args.contains("hold")
        func pump(_ s: Double = 0.2) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
        var failures = 0
        func check(_ ok: Bool, _ what: String) {
            print("\(ok ? "ok  " : "FAIL") \(what)")
            if !ok { failures += 1 }
        }
        guard let png = WhiteboardView.syntheticShot(), let screen = NSScreen.main else { exit(1) }

        var saved: Data?
        var cancelled = false
        let wb = Whiteboard()
        var visibility: [Bool] = []
        wb.onVisibility = { visibility.append($0) }
        wb.present(png: png, dark: true, screen: screen,
                   onSave: { saved = $0 }, onCancel: { cancelled = true })
        pump(0.4)
        guard let win = app.windows.first(where: { $0.contentView is WhiteboardView }),
              let view = win.contentView as? WhiteboardView else { print("FAIL no window"); exit(1) }
        // isKeyWindow is NOT assertable from this harness: a bare CLI binary
        // can't take activation from the terminal (NSApp.isActive stays false),
        // and GridOverlay — the shipped window this pattern copies — reports
        // key=false here too. What IS assertable is the structural guarantee a
        // borderless window normally lacks, plus first-responder wiring.
        check(win.canBecomeKey, "borderless window can become key (KeyableWindow)")
        check(win.isVisible, "window is on screen")
        check(win.firstResponder === view, "view is first responder")
        check(visibility == [true], "onVisibility(true) mirrored to the tap")

        // Synthesized pen drag across the image (window coords == view coords:
        // the view is the contentView at the origin).
        func mouse(_ type: NSEvent.EventType, _ p: NSPoint, clicks: Int = 1) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: 0,
                               windowNumber: win.windowNumber, context: nil,
                               eventNumber: 0, clickCount: clicks, pressure: 1)!
        }
        let box = view.imageRect
        view.mouseDown(with: mouse(.leftMouseDown, NSPoint(x: box.minX + 40, y: box.minY + 40)))
        for i in 1...6 {
            view.mouseDragged(with: mouse(.leftMouseDragged,
                NSPoint(x: box.minX + 40 + CGFloat(i) * 20, y: box.minY + 40 + CGFloat(i) * 8)))
        }
        view.mouseUp(with: mouse(.leftMouseUp, NSPoint(x: box.minX + 160, y: box.minY + 88)))
        check(view.strokeCount == 1, "pen drag committed one stroke")

        // Text tool: click places a field editor, typing commits as a stroke.
        view.selectTool(.text)
        view.mouseDown(with: mouse(.leftMouseDown, NSPoint(x: box.midX, y: box.midY)))
        pump()
        check(view.isEditingText, "text click opened an entry field")
        check(win.firstResponder !== view, "field editor took first responder")
        view.activeTextField?.stringValue = "annotated"
        view.commitActiveText()
        pump()
        check(!view.isEditingText && view.strokeCount == 2, "text committed as a stroke")

        // Esc funnel: first Esc cancels a live entry, the window stays up.
        view.mouseDown(with: mouse(.leftMouseDown, NSPoint(x: box.midX, y: box.minY + 30)))
        pump()
        view.activeTextField?.stringValue = "discard me"
        wb.handleEscape()
        pump()
        check(!view.isEditingText && view.strokeCount == 2, "esc cancelled the text entry only")
        check(wb.isVisible && !cancelled, "whiteboard still up after entry-cancel")

        // Undo drops the last committed stroke.
        view.undo()
        check(view.strokeCount == 1, "undo popped the text stroke")

        // Circle: a drag commits one shape, like rect.
        view.selectTool(.circle)
        view.mouseDown(with: mouse(.leftMouseDown, NSPoint(x: box.minX + 200, y: box.minY + 40)))
        view.mouseDragged(with: mouse(.leftMouseDragged, NSPoint(x: box.minX + 260, y: box.minY + 90)))
        view.mouseUp(with: mouse(.leftMouseUp, NSPoint(x: box.minX + 260, y: box.minY + 90)))
        check(view.strokeCount == 2, "circle drag committed one stroke")

        // Polygon: clicks place vertices; clicking back on vertex 1 closes it.
        view.selectTool(.polygon)
        let tri = [NSPoint(x: box.minX + 60, y: box.minY + 150), NSPoint(x: box.minX + 160, y: box.minY + 150),
                   NSPoint(x: box.minX + 110, y: box.minY + 220)]
        for p in tri {
            view.mouseDown(with: mouse(.leftMouseDown, p)); view.mouseUp(with: mouse(.leftMouseUp, p))
        }
        view.mouseMoved(with: mouse(.mouseMoved, NSPoint(x: box.minX + 80, y: box.minY + 180)))
        check(view.isDrawingPolygon && view.strokeCount == 2, "polygon in progress, nothing committed yet")
        let near1 = NSPoint(x: tri[0].x + 3, y: tri[0].y - 2)
        view.mouseDown(with: mouse(.leftMouseDown, near1)); view.mouseUp(with: mouse(.leftMouseUp, near1))
        check(!view.isDrawingPolygon && view.strokeCount == 3, "click on vertex 1 closed the polygon")
        // …and if that close was a double-click, its 2nd click starts nothing.
        view.mouseDown(with: mouse(.leftMouseDown, near1, clicks: 2)); view.mouseUp(with: mouse(.leftMouseUp, near1, clicks: 2))
        check(!view.isDrawingPolygon, "double-click on vertex 1 didn't start a stray polygon")

        // Double-click closes too (its first click places the last vertex).
        let quad = [NSPoint(x: box.minX + 220, y: box.minY + 150), NSPoint(x: box.minX + 300, y: box.minY + 150),
                    NSPoint(x: box.minX + 300, y: box.minY + 220)]
        for p in quad {
            view.mouseDown(with: mouse(.leftMouseDown, p)); view.mouseUp(with: mouse(.leftMouseUp, p))
        }
        let last = NSPoint(x: box.minX + 220, y: box.minY + 220)
        view.mouseDown(with: mouse(.leftMouseDown, last)); view.mouseUp(with: mouse(.leftMouseUp, last))
        view.mouseDown(with: mouse(.leftMouseDown, last, clicks: 2)); view.mouseUp(with: mouse(.leftMouseUp, last, clicks: 2))
        check(!view.isDrawingPolygon && view.strokeCount == 4, "double-click closed the polygon")

        // Mid-polygon: ⌘Z takes back a vertex, Esc discards the shape but keeps the board.
        for p in tri {
            view.mouseDown(with: mouse(.leftMouseDown, p)); view.mouseUp(with: mouse(.leftMouseUp, p))
        }
        view.undo(); view.undo()
        check(view.isDrawingPolygon && view.strokeCount == 4, "undo removed vertices, not strokes")
        wb.handleEscape()
        check(!view.isDrawingPolygon && view.strokeCount == 4, "esc discarded the half-drawn polygon")
        check(wb.isVisible && !cancelled, "whiteboard still up after polygon-cancel")

        // Two vertices then ⏎-equivalent: not a polygon, dropped.
        for p in tri.prefix(2) {
            view.mouseDown(with: mouse(.leftMouseDown, p)); view.mouseUp(with: mouse(.leftMouseUp, p))
        }
        view.finishPolygon()
        check(!view.isDrawingPolygon && view.strokeCount == 4, "2-vertex polygon dropped on finish")

        // Line: a drag commits one stroke; a bare click (<3pt) doesn't.
        view.selectTool(.line)
        view.mouseDown(with: mouse(.leftMouseDown, NSPoint(x: box.minX + 40, y: box.minY + 240)))
        view.mouseDragged(with: mouse(.leftMouseDragged, NSPoint(x: box.minX + 200, y: box.minY + 250)))
        view.mouseUp(with: mouse(.leftMouseUp, NSPoint(x: box.minX + 200, y: box.minY + 250)))
        view.mouseDown(with: mouse(.leftMouseDown, NSPoint(x: box.minX + 300, y: box.minY + 240)))
        view.mouseUp(with: mouse(.leftMouseUp, NSPoint(x: box.minX + 301, y: box.minY + 240)))
        check(view.strokeCount == 5, "line drag committed one stroke, bare click none")

        // Blur rect: a drag commits one region; a bare click doesn't.
        view.selectTool(.blurRect)
        view.mouseDown(with: mouse(.leftMouseDown, NSPoint(x: box.minX + 40, y: box.minY + 100)))
        view.mouseDragged(with: mouse(.leftMouseDragged, NSPoint(x: box.minX + 180, y: box.minY + 160)))
        view.mouseUp(with: mouse(.leftMouseUp, NSPoint(x: box.minX + 180, y: box.minY + 160)))
        view.mouseDown(with: mouse(.leftMouseDown, NSPoint(x: box.minX + 300, y: box.minY + 100)))
        view.mouseUp(with: mouse(.leftMouseUp, NSPoint(x: box.minX + 301, y: box.minY + 100)))
        check(view.strokeCount == 6, "blur rect drag committed one region, bare click none")

        // Blur polygon: same vertex state machine as polygon; ⏎-equivalent closes.
        view.selectTool(.blurPolygon)
        for p in quad {
            view.mouseDown(with: mouse(.leftMouseDown, p)); view.mouseUp(with: mouse(.leftMouseUp, p))
        }
        check(view.isDrawingPolygon && view.strokeCount == 6, "blur polygon in progress")
        view.finishPolygon()
        check(!view.isDrawingPolygon && view.strokeCount == 7, "blur polygon committed on finish")

        // Save composites at the source's pixel size and dismisses.
        view.save()
        pump()
        check(saved != nil, "save produced a PNG")
        if let saved, let rep = NSBitmapImageRep(data: saved) {
            check(rep.pixelsWide == 900 && rep.pixelsHigh == 560,
                  "export kept source resolution (\(rep.pixelsWide)x\(rep.pixelsHigh))")
        }
        check(!wb.isVisible, "save dismissed the window")
        check(visibility == [true, false], "onVisibility(false) mirrored on dismiss")

        // Second Esc path: no live entry → the whole board cancels.
        wb.present(png: png, dark: true, screen: screen, onSave: { _ in }, onCancel: { cancelled = true })
        pump(0.3)
        if hold {
            print("holding the window for 6s — screenshot it now")
            pump(6)
        }
        wb.handleEscape()
        pump()
        check(cancelled && !wb.isVisible, "esc with no entry closed the board")

        print(failures == 0 ? "PASS" : "FAILED \(failures)")
        exit(failures == 0 ? 0 : 1)
    }

case "chat-live-test":
    // Opens a real chat window and pumps the run loop so the deferred
    // scrollToBottom() actually executes — exercises the live crash path.
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let cc = ChatWindowController(config: Config.load())
        cc.present()
        cc.send("Say hello in exactly three words.")   // exercises streaming + scroll
        RunLoop.main.run(until: Date().addingTimeInterval(8))
        print("survived")
    }

case "meeting-test":
    // meeting-test <me-audio> [them-audio] [--enhance] [--save] [--notes "text"]
    // Runs the Meeting Notes pipeline on files: LiveTranscriber per speaker →
    // echo-cleaned turns → (optionally) the enhancer. --save writes the result
    // into the real Meetings folder so it shows up in the window.
    let files = args.dropFirst().prefix { !$0.hasPrefix("--") }.map { URL(fileURLWithPath: $0) }
    guard let meFile = files.first else { print("usage: meeting-test <me-audio> [them-audio] [--enhance] [--save] [--notes text]"); exit(1) }
    let themFile = files.count > 1 ? files[1] : nil
    let cfg = Config.load()
    let locale = Locale(identifier: cfg.localeIdentifier)
    var notes = ""
    if let i = args.firstIndex(of: "--notes"), args.count > i + 1 { notes = args[i + 1] }
    do {
        let started = Date()
        // --room <enroll-audio|none>: label in-room speakers on the "me" file.
        var enrollment: [Float]? = nil
        if let i = args.firstIndex(of: "--room"), args.count > i + 1 {
            enrollment = args[i + 1] == "none" ? [] : ((try? AudioConverter(sampleRate: 16_000).resampleAudioFile(URL(fileURLWithPath: args[i + 1]))) ?? [])
        }
        let roomEnrollment = enrollment
        var m = try runBlocking { try await meetingTestRun(me: meFile, them: themFile, locale: locale, roomEnrollment: roomEnrollment) }
        m.notes = notes
        if let i = args.firstIndex(of: "--agenda"), args.count > i + 1 { m.agenda = args[i + 1] }
        FileHandle.standardError.write("(\(m.segments.count) segments in \(String(format: "%.1f", Date().timeIntervalSince(started)))s)\n".data(using: .utf8)!)
        for seg in m.segments.sorted(by: { $0.start < $1.start }) {
            print(String(format: "  %6.1fs %@ %@", seg.start, seg.speaker, seg.text))
        }
        print("\n--- transcript ---\n" + MeetingText.plain(m))
        if args.contains("--enhance") {
            let snapshot = m
            let (raw, engine) = try runBlocking { try await MeetingEnhancer.enhance(snapshot, config: cfg) }
            let (title, body) = MeetingEnhancer.splitTitle(raw)
            m.title = title ?? ""
            m.enhanced = body
            print("\n--- enhanced (\(engine)) — title: \(title ?? "nil") ---\n" + body)
        }
        if args.contains("--live") {
            // The live-assist refresh and an Ask, on this transcript (real AI call).
            let snapshot = m
            let t0 = Date()
            let live = try runBlocking { try await MeetingLive.refresh(snapshot, config: cfg) }
            print("\n--- live (\(String(format: "%.1f", Date().timeIntervalSince(t0)))s) ---\n" + live)
            var again = m
            again.live = live
            let snap2 = again
            let t1 = Date()
            let stable = try runBlocking { try await MeetingLive.refresh(snap2, config: cfg) }
            print("\n--- live refresh #2 with PREVIOUS (\(String(format: "%.1f", Date().timeIntervalSince(t1)))s) ---\n" + stable)
            let q = "What deadline was mentioned?"
            let a = try runBlocking { try await MeetingLive.ask(q, snapshot, config: cfg) }
            print("\n--- ask: \(q) ---\n" + a)
        }
        if args.contains("--save") { MeetingStore.save(m); print("\nsaved \(m.id)") }
    } catch {
        print("meeting-test failed: \(error)"); exit(1)
    }

case "meeting-preview":
    // Offscreen render of the Meeting Notes window (sample data, transcript tab).
    let out = args.count >= 2 ? args[1] : "meeting-preview.png"
    MainActor.assumeIsolated {
        var cfg = Config.load()
        if args.count >= 3, args[2] == "light" { cfg.appearance = .light }
        if args.count >= 3, args[2] == "dark" { cfg.appearance = .dark }
        let mc = MeetingNotesController(config: cfg)
        guard let window = mc.window else { exit(1) }
        let w = args.first { $0.hasPrefix("w=") }.flatMap { Double($0.dropFirst(2)) } ?? 940
        window.setContentSize(NSSize(width: w, height: 640))
        mc.previewSeed()
        if args.contains("enhanced") { mc.previewTab(1) }
        if args.contains("bycontext") { mc.previewGroup(.context) }
        if args.contains("nogroup") { mc.previewGroup(.none) }
        // Filters: ctx=Home|Work|none, date=0-4 (any/today/7d/30d/year), len=0-3 (any/<15/15-45/>45).
        func arg(_ k: String) -> String? { args.first { $0.hasPrefix(k + "=") }.map { String($0.dropFirst(k.count + 1)) } }
        if arg("ctx") != nil || arg("date") != nil || arg("len") != nil {
            mc.previewFilters(context: arg("ctx"), date: arg("date").flatMap(Int.init), length: arg("len").flatMap(Int.init))
        }
        if args.contains("notes") { mc.previewTab(0) }
        var picFolder: String?
        if args.contains("pics") { picFolder = mc.previewPicture() }
        if args.contains("live"), let rep = mc.previewLive(), let data = rep.representation(using: .png, properties: [:]) {
            let panelOut = (out as NSString).deletingPathExtension + "-panel.png"
            try? data.write(to: URL(fileURLWithPath: panelOut))
            print("wrote \(panelOut)")
        }
        defer { if let picFolder { try? FileManager.default.removeItem(at: MeetingImages.dir(picFolder)) } }
        if args.contains("export") {
            // The Export sheet with the first day ticked; its text beside it.
            let sheet = mc.previewExport(selectDayRow: 0)
            let base = (out as NSString).deletingPathExtension
            try? sheet.exportText.write(toFile: base + "-export.md", atomically: true, encoding: .utf8)
            print("export: \(sheet.testSizeText) → \(base)-export.md")
            if let c = sheet.window.contentView {
                c.layoutSubtreeIfNeeded()
                if let rep = c.bitmapImageRepForCachingDisplay(in: c.bounds) {
                    c.cacheDisplay(in: c.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: base + "-export.png"))
                    print("wrote \(base)-export.png")
                }
            }
        }
        if let i = args.firstIndex(of: "--onenote-html"), args.count > i + 1, let m = mc.previewMeeting {
            // The exact page body OneNote would receive, plus its picture parts.
            let (html, parts) = OneNotePageBuilder.build(m)
            try? html.write(toFile: args[i + 1], atomically: true, encoding: .utf8)
            print("onenote html → \(args[i + 1]); parts: " + parts.map { "\($0.name) \($0.type) \($0.data.count)B" }.joined(separator: ", "))
            print("markdown export:\n" + MeetingText.markdown(m).prefix(400))
        }
        window.layoutIfNeeded()
        guard let content = window.contentView else { exit(1) }
        content.layoutSubtreeIfNeeded()
        if let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
            content.cacheDisplay(in: content.bounds, to: rep)
            if let data = rep.representation(using: .png, properties: [:]) {
                try? data.write(to: URL(fileURLWithPath: out))
                print("wrote \(out)")
            }
        }
    }

case "pictures-test":
    // Pictures in meeting notes: paste an image into the real editor class,
    // check the Markdown it produces, reload it, and check text-wins paste.
    MainActor.assumeIsolated {
        _ = NSApplication.shared
        var fails = 0
        func check(_ name: String, _ ok: Bool) { print("\(ok ? "PASS" : "FAIL") — \(name)"); if !ok { fails += 1 } }
        let mid = "pictures-test-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(at: MeetingImages.dir(mid)) }
        let tv = NotesTextView(frame: NSRect(x: 0, y: 0, width: 500, height: 400))
        tv.isRichText = true
        tv.isEditable = true
        tv.saveImage = { img in MeetingImages.save(img, meetingID: mid).flatMap { MeetingImages.attachment(meetingID: mid, fileName: $0) } }
        tv.string = "before"
        tv.setSelectedRange(NSRange(location: 6, length: 0))
        let img = NSImage(size: NSSize(width: 1200, height: 600), flipped: false) { r in NSColor.red.setFill(); r.fill(); return true }
        let pb = NSPasteboard(name: NSPasteboard.Name("pt-pictures-test"))
        pb.clearContents(); pb.writeObjects([img])
        check("image paste accepted", tv.readSelection(from: pb))
        tv.insertText("after", replacementRange: tv.selectedRange())
        let md = MeetingImages.markdown(tv.attributedString())
        print("markdown: \(md.debugDescription)")
        let refs = MeetingImages.references(in: md)
        check("one picture referenced", refs.count == 1)
        check("picture on its own line", md.hasPrefix("before\n![](") && md.hasSuffix(")\nafter"))
        check("file saved", refs.first.map { FileManager.default.fileExists(atPath: MeetingImages.url(mid, $0).path) } ?? false)
        let back = MeetingImages.attributed(md, meetingID: mid, attributes: [:])
        check("round trip is lossless", MeetingImages.markdown(back) == md)
        check("drawn ≤ 480pt wide", (back.attribute(.attachment, at: 7, effectiveRange: nil) as? NSTextAttachment)?.bounds.width ?? 999 <= 480)
        pb.clearContents(); pb.setString("plain words", forType: .string); pb.setData(img.tiffRepresentation, forType: .tiff)
        check("text + image pasteboard pastes as text", MeetingImages.images(on: pb).isEmpty)
        pb.clearContents(); pb.setString("https://example.com/a.png", forType: .string); pb.setData(img.tiffRepresentation, forType: .tiff)
        check("link + image pastes as picture", MeetingImages.images(on: pb).count == 1)
        check("enhancer sees [picture]", MeetingImages.rewrite(md) { _ in "[picture]" } == "before\n[picture]\nafter")
        exit(fails == 0 ? 0 : 1)
    }

case "export-test":
    // Meeting export text: order, sections, picture stripping, heading levels.
    MainActor.assumeIsolated {
        _ = NSApplication.shared
        var fails = 0
        func check(_ name: String, _ ok: Bool) { print("\(ok ? "PASS" : "FAIL") — \(name)"); if !ok { fails += 1 } }
        let now = Date()
        var a = Meeting.blank(context: "Work")
        a.title = "Later call"; a.created = now; a.recordedSeconds = 1860
        a.enhanced = "- quote is $18,400\n\n## Action items\n- [ ] Me — approve\n\n![](pic-1.png)"
        a.agenda = "Quote\nPermit"
        a.live = "## Questions to ask\n- permit?"
        a.segments = [MeetingSegment(speaker: "them", start: 3, text: "We can start the 12th.")]
        var b = Meeting.blank()
        b.title = "Earlier call"; b.created = now.addingTimeInterval(-3600); b.notes = "rough note"
        let o = MeetingExportOptions()
        let t = MeetingExport.text([a, b], o)
        check("header counts meetings", t.hasPrefix("2 meetings exported"))
        check("oldest first", (t.range(of: "# Earlier call")?.lowerBound ?? t.endIndex) < (t.range(of: "# Later call")?.lowerBound ?? t.startIndex))
        check("separated by a rule", t.contains("\n\n---\n\n# "))
        check("meta line has length + context", t.contains(" · 31 min · Work"))
        check("agenda section", t.contains("## Agenda\n\nQuote\nPermit"))
        check("enhanced headings demoted", t.contains("### Action items") && !t.contains("\n## Action items"))
        check("pictures become [picture]", t.contains("[picture]") && !t.contains("pic-1.png"))
        check("transcript included", t.contains("Them: We can start the 12th."))
        check("live off by default", !t.contains("Questions to ask"))
        var o2 = o; o2.transcript = false; o2.live = true; o2.enhanced = false
        let t2 = MeetingExport.text([a], o2)
        check("single meeting has no header", t2.hasPrefix("# Later call"))
        check("toggles respected", !t2.contains("Transcript") && t2.contains("### Questions to ask") && !t2.contains("18,400"))
        check("empty sections skipped", !MeetingExport.text([b], o).contains("## Agenda"))
        check("file name", MeetingExport.fileName([a, b]).hasPrefix("Power_Tools_Meetings_") && MeetingExport.fileName([a]).hasSuffix(".md"))
        check("day label today", MeetingExport.dayLabel(now) == "Today")
        let sheet = MeetingExportSheet(meetings: [a, b], preselect: [])
        check("starts with nothing selected", sheet.selected.isEmpty && sheet.testSizeText == "Nothing selected")
        sheet.testToggleDay(0)
        check("ticking the day selects both", sheet.selected.count == 2)
        print("size: \(sheet.testSizeText)")
        sheet.testToggleDay(0)
        check("ticking it again clears it", sheet.selected.isEmpty)
        exit(fails == 0 ? 0 : 1)
    }

case "dictate-self-test":
    // Dictation into Power Tools' OWN text boxes: target resolution + insert.
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        var fails = 0
        func check(_ name: String, _ ok: Bool) { print("\(ok ? "PASS" : "FAIL") — \(name)"); if !ok { fails += 1 } }
        let w = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 500, height: 300),
                         styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        let tv = NotesTextView(frame: NSRect(x: 0, y: 40, width: 500, height: 260))
        tv.isEditable = true; tv.allowsUndo = true
        let field = NSTextField(frame: NSRect(x: 10, y: 5, width: 300, height: 24))
        w.contentView?.addSubview(tv); w.contentView?.addSubview(field)
        w.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)
        w.makeFirstResponder(tv)
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        tv.string = "Roof quote"
        tv.setSelectedRange(NSRange(location: 10, length: 0))
        let t1 = OwnTextTarget.current(frontmostIsSelf: true)
        check("notes text view resolves as the target", t1 === tv)
        check("not a target when another app is front", OwnTextTarget.current(frontmostIsSelf: false) == nil)
        OwnTextTarget.insert("is approved.", into: t1)
        check("inserted at cursor with a space: \"\(tv.string)\"", tv.string == "Roof quote is approved.")
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))   // dictations land in separate event passes
        tv.setSelectedRange(NSRange(location: 5, length: 5))   // select "quote"
        OwnTextTarget.insert("estimate", into: t1)
        check("replaces the selection: \"\(tv.string)\"", tv.string == "Roof estimate is approved.")
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        tv.undoManager?.undo()
        check("undo works: \"\(tv.string)\"", tv.string == "Roof quote is approved.")
        // hold + P into our own box: exact text, no spacing guess, one undo step.
        tv.setSelectedRange(NSRange(location: (tv.string as NSString).length, length: 0))
        let tsv = AdvancedPaste.run(AdvancedPaste.transforms.first { $0.id == "joinlist" }!,
                                    on: PasteInput(text: "WO-1\nWO-2", html: nil, rtf: nil, image: nil))
        if case .text(let out) = tsv { OwnTextTarget.paste(out, into: t1) }
        check("advanced paste lands exactly: \"\(tv.string)\"", tv.string == "Roof quote is approved.WO-1, WO-2")
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        tv.undoManager?.undo()
        check("advanced paste undoes in one step: \"\(tv.string)\"", tv.string == "Roof quote is approved.")
        tv.isEditable = false
        check("read-only view is not a target", OwnTextTarget.current(frontmostIsSelf: true) == nil)
        w.makeFirstResponder(field)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        let t2 = OwnTextTarget.current(frontmostIsSelf: true)
        check("focused text field resolves (field editor)", t2 != nil)
        OwnTextTarget.insert("who pulls the permit?", into: t2)
        check("text field got it: \"\(field.stringValue)\"", field.stringValue == "who pulls the permit?")
        w.orderOut(nil)
        check("closed window: insert refuses", !OwnTextTarget.insert("x", into: t2))
        exit(fails == 0 ? 0 : 1)
    }

case "ax-self-test":
    // Can Power Tools move ITS OWN windows through the same AX calls the snap
    // features use on other apps? (Meeting Notes is the first real document window.)
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let w = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 500, height: 300),
                         styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        w.title = "ax-self-test"
        w.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)
        RunLoop.main.run(until: Date().addingTimeInterval(1.0))
        print("trusted:", AXIsProcessTrusted(), "frontmost is self:", NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid())
        let axApp = AXUIElementCreateApplication(getpid())
        var focused: CFTypeRef?
        let r1 = AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &focused)
        print("focused window query:", r1.rawValue, focused != nil ? "got window" : "nil")
        if let f = focused, CFGetTypeID(f) == AXUIElementGetTypeID() {
            let win = f as! AXUIElement
            var settable = DarwinBoolean(false)
            AXUIElementIsAttributeSettable(win, kAXPositionAttribute as CFString, &settable)
            var p = CGPoint(x: 40, y: 80)
            let r2 = AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &p)!)
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            print("position settable:", settable.boolValue, "set result:", r2.rawValue, "window frame now:", w.frame)
        }
        // The fix: own windows resolve as .own and move directly.
        var fails = 0
        func check(_ name: String, _ ok: Bool) { print("\(ok ? "PASS" : "FAIL") — \(name)"); if !ok { fails += 1 } }
        if case .own(let found)? = WindowManager.frontmostWindow() { check("front window resolves to our own NSWindow", found === w) }
        else { check("front window resolves to our own NSWindow", false) }
        let vf = (w.screen ?? NSScreen.main!).visibleFrame
        let r = WindowManager.snap(edge: .left, fraction: 0.5)
        check("snap left half moves it", r != nil && abs(w.frame.minX - vf.minX) < 1 && abs(w.frame.width - vf.width / 2) < 1
              && abs(w.frame.height - vf.height) < 1)
        check("snap result carries the window number", r?.windowID == CGWindowID(w.windowNumber))
        check("maximize fills the visible frame", WindowManager.maximize() && abs(w.frame.width - vf.width) < 1)
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
                            styleMask: [.titled, .resizable, .utilityWindow], backing: .buffered, defer: false)
        panel.orderFront(nil)
        if case .own(let found)? = WindowManager.frontmostWindow() { check("panels are never the target", !(found is NSPanel)) }
        exit(fails == 0 ? 0 : 1)
    }

case "live-auto-test":
    // Live must refresh ON ITS OWN while recording. Scripted lines arrive over
    // ~40 s with the interval shortened to 12 s; nothing calls refresh directly.
    MainActor.assumeIsolated {
        _ = NSApplication.shared
        MeetingLive.interval = 12
        let mc = MeetingNotesController(config: Config.load())
        let script: [(TimeInterval, String, String)] = [
            (1, "them", "Okay, quick sync on the barn roof. The contractor can start on the twelfth if we approve the quote by Friday."),
            (4, "me", "Got it. I'll approve the quote today."),
            (8, "them", "The quote is eighteen thousand four hundred, not including gutters."),
            (20, "me", "Let's get a separate number for gutters. Dana, can you call them about that?"),
            (26, "them", "Sure, I'll call them tomorrow morning."),
            (33, "me", "And I'll ask Mike about moving the hay out of the loft."),
        ]
        let id = mc.testAutoLive(script.map { ($0.0, MeetingSegment(speaker: $0.1, start: $0.0, text: $0.2)) })
        let start = Date()
        var lastRefreshes = 0
        while Date().timeIntervalSince(start) < 75 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.5))
            let st = mc.testLiveState(id)
            if st.refreshes != lastRefreshes {
                lastRefreshes = st.refreshes
                print(String(format: "t=%4.1fs auto refresh #%d started", Date().timeIntervalSince(start), st.refreshes))
            }
        }
        let st = mc.testLiveState(id)
        print("--- final live list (\(st.refreshes) automatic refreshes) ---\n" + (st.live ?? "(none)"))
        mc.testStop(id)
        let ok = st.refreshes >= 2 && st.live != nil
        print(ok ? "PASS — refreshed automatically" : "FAIL — expected ≥2 automatic refreshes")
        exit(ok ? 0 : 1)
    }

case "chat-preview":
    // Offscreen render of the AI chat window for design checks.
    let out = args.count >= 2 ? args[1] : "chat-preview.png"
    MainActor.assumeIsolated {
        var cfg = Config.load()
        if args.count >= 3, args[2] == "light" { cfg.appearance = .light }
        if args.count >= 3, args[2] == "dark" { cfg.appearance = .dark }
        let cc = ChatWindowController(config: cfg)
        guard let window = cc.window else { exit(1) }
        window.setContentSize(NSSize(width: 520, height: 620))
        cc.previewSeed()
        window.layoutIfNeeded()
        guard let content = window.contentView else { exit(1) }
        content.layoutSubtreeIfNeeded()
        if let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
            content.cacheDisplay(in: content.bounds, to: rep)
            if let data = rep.representation(using: .png, properties: [:]) {
                try? data.write(to: URL(fileURLWithPath: out))
                print("wrote \(out)")
            }
        }
    }

case "macroring-test":
    // The bug this exists for: the panel is clamped on screen, so its centre
    // is NOT under the pointer. Summon near the top of the display and the
    // pointer sits above the middle — the ring then read "up" before any flick
    // and fired whatever lived there (Move, which opens the board). Aiming now
    // measures from the pointer, so these hold wherever the panel had to sit.
    MainActor.assumeIsolated {
        _ = NSApplication.shared
        var fails = 0
        func check(_ name: String, _ ok: Bool) {
            print("\(ok ? "PASS" : "FAIL") — \(name)")
            if !ok { fails += 1 }
        }
        let moves = ["APS", "NJAW", "KYAW", "0_Actions", "MWS", "RFP"].map {
            Config.MacroButton(title: $0, text: $0, pressReturn: true,
                               menuPath: Config.MacroButton.moveMenuPath)
        }
        let acts = [("Delete", "delete"), ("Archive", "cmd+shift+m"), ("Flag", "cmd+shift+g")].map {
            Config.MacroButton(title: $0.0, chord: $0.1, group: "Actions")
        }
        let v = MacroRingView(appName: "Outlook", buttons: moves + acts, moveSearch: true)
        v.frame = NSRect(origin: .zero, size: v.fittingSize)
        check("sectors are Move · Actions · Favorites — got \(v.groupTitlesForTest)",
              v.groupTitlesForTest == ["Move", "Actions", "Favorites"])

        // Pointer in the middle: the plain case.
        let mid = NSPoint(x: v.bounds.midX, y: v.bounds.midY)
        v.hub = mid
        check("down aims at Favorites", v.sectorForTest(NSPoint(x: mid.x, y: mid.y - 90)) == 2)
        check("right aims at Actions", v.sectorForTest(NSPoint(x: mid.x + 90, y: mid.y)) == 1)
        check("up aims at Move", v.sectorForTest(NSPoint(x: mid.x, y: mid.y + 90)) == 0)

        // Pointer near the top of a panel that had to be clamped downward —
        // the exact shape of the reported bug.
        let high = NSPoint(x: v.bounds.midX, y: v.bounds.maxY - 60)
        v.hub = high
        check("clamped panel: down STILL aims at Favorites, not Move",
              v.sectorForTest(NSPoint(x: high.x, y: high.y - 90)) == 2)
        check("clamped panel: up still aims at Move",
              v.sectorForTest(NSPoint(x: high.x, y: high.y + 40)) == 0)
        // What the old code did: measure from the panel's middle instead.
        let asBefore = atan2(high.y - 90 - v.bounds.midY, 0) > 0
        check("…and measuring from the panel centre would have said UP (the bug)", asBefore)

        // Digits. The tap only swallows a digit when something is listening,
        // and the ring had no flag of its own — macroPadVisible is the board's,
        // so hold+digit fell through to the app and did nothing at all.
        var live = -1
        var fired: String?
        v.onLevelChange = { live = $0 }
        v.onPick = { fired = $0.title }
        check("inner ring: no digits live (they belong to the app)", live == -1 || live == 0)
        v.openForTest(2)                      // Favorites
        check("opening Favorites arms 6 digits — got \(live)", live == 6)
        v.fireDigit(2)
        check("digit 3 fires the third folder — got \(fired ?? "nothing")", fired == "KYAW")
        fired = nil
        v.fireDigit(9)
        check("a digit past the column fires nothing", fired == nil)

        print(fails == 0 ? "ALL PASS" : "\(fails) FAILED")
        exit(fails == 0 ? 0 : 1)
    }

case "macroring-preview":
    // The ring under the cursor. No args = the inner ring (the columns);
    // "open=N" opens column N's buttons; "hover=N" highlights one.
    let out = args.count >= 2 ? args[1] : "macroring-preview.png"
    MainActor.assumeIsolated {
        _ = NSApplication.shared
        let moves = ["APS", "NJAW", "KYAW", "0_Actions", "MWS", "RFP"].map {
            Config.MacroButton(title: $0, text: $0, pressReturn: true,
                               menuPath: Config.MacroButton.moveMenuPath)
        }
        let acts = [("Delete", "delete"), ("Archive", "cmd+shift+m"), ("Flag", "cmd+shift+g")].map {
            Config.MacroButton(title: $0.0, chord: $0.1, group: "Actions")
        }
        let v = MacroRingView(appName: "Outlook", buttons: moves + acts, moveSearch: true)
        v.frame = NSRect(origin: .zero, size: v.fittingSize)
        if let openArg = args.first(where: { $0.hasPrefix("open=") }),
           let g = Int(openArg.dropFirst(5)) {
            let hoverArg = args.first { $0.hasPrefix("hover=") }
            v.previewOpen(group: g, hover: hoverArg.flatMap { Int($0.dropFirst(6)) })
        }
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { exit(1) }
        v.cacheDisplay(in: v.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: out))
            print("wrote \(out) — macro ring \(Int(v.bounds.width))x\(Int(v.bounds.height))")
        }
    }

case "macropad-preview":
    // Offscreen render of the macro pad for design checks (sample profile,
    // second button shown as a keyword-suggested match). Flags: "light",
    // "mini" (traffic strip).
    let out = args.count >= 2 ? args[1] : "macropad-preview.png"
    let dark = !args.contains("light")
    let mini = args.contains("mini")
    let columns = args.contains("columns")   // Outlook-shaped: Favorites | Actions | Move search
    MainActor.assumeIsolated {
        _ = NSApplication.shared   // the search box is a real NSTextField; it needs an app to draw
        let buttons: [Config.MacroButton] = columns
            ? ["Invoices", "Projects", "Receipts", "Travel", "Newsletters", "Clients"]
                .map { Config.MacroButton(title: $0, text: $0, pressReturn: true, menuPath: Config.MacroButton.moveMenuPath) }
              + [Config.MacroButton(title: "Delete", chord: "delete"),
                 Config.MacroButton(title: "Archive", text: "archive", pressReturn: true,
                                    menuPath: Config.MacroButton.moveMenuPath, group: "Actions"),
                 Config.MacroButton(title: "Flag", chord: "ctrl+1")]
            : ["Invoices", "Projects", "Receipts", "Travel", "Newsletters", "Archive"]
                .map { Config.MacroButton(title: $0, chord: "cmd+shift+m", text: $0, pressReturn: true) }
        let v = MacroPadView(dark: dark)
        // "summon" renders the fire-once shape: no window controls, no chord.
        v.chromeless = args.contains("summon")
        v.configure(appName: "Microsoft Outlook", buttons: buttons, dark: dark,
                    hotkeyName: "Option + Shift", mini: mini)
        v.frame = NSRect(origin: .zero, size: v.fittingSize)
        v.layoutSubtreeIfNeeded()
        v.previewState(hover: mini ? nil : 4, suggested: [1])
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { exit(1) }
        v.cacheDisplay(in: v.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: out)); print("wrote \(out)")
        }
    }

case "macropad-live-test":
    // Dock + mini geometry diagnostic: presents a REAL pad, walks it through
    // drop points (left-edge dead zone, exact left anchor, right spawn), snaps,
    // and toggles mini via a synthesized click on the header "–" — printing the
    // panel frame after every step. No real mouse needed.
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        // The harness snaps/persists for real — shield the user's live
        // placement file and put it back on the way out.
        let placementURL = Config.appSupportDir.appendingPathComponent("pad-placement.json")
        let placementBackup = try? Data(contentsOf: placementURL)
        func finish(_ code: Int32) -> Never {
            if let placementBackup { try? placementBackup.write(to: placementURL, options: .atomic) }
            else { try? FileManager.default.removeItem(at: placementURL) }
            exit(code)
        }
        // Never the frontmost app as-is: when that is Power Tools itself (or
        // nil) present() leaves currentBundleID unset, the test profile matches
        // nothing, and every size assertion below silently measures an EMPTY
        // pad instead of a four-button one.
        let front = [NSWorkspace.shared.frontmostApplication]
            .compactMap { $0 }
            .first { $0.bundleIdentifier != "com.grc.whisper" }
            ?? NSWorkspace.shared.runningApplications.first {
                $0.activationPolicy == .regular && $0.bundleIdentifier != "com.grc.whisper"
            }
        let buttons = ["Invoices", "Projects", "Receipts", "Travel"]
            .map { Config.MacroButton(title: $0, chord: "cmd+shift+m", text: $0, pressReturn: true) }
        let profile = Config.MacroProfile(bundleID: front?.bundleIdentifier ?? "com.apple.finder",
                                          name: front?.localizedName ?? "Finder", buttons: buttons)
        guard let screen = NSScreen.main else { finish(1) }
        let vf = screen.visibleFrame
        let pad = MacroPad()
        pad.present(profiles: [profile], dark: true, screen: screen, hotkeyName: "test",
                    frontApp: front, onAction: { _, _ in })
        func pump(_ s: Double = 0.25) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
        pump()
        guard let panel = app.windows.compactMap({ $0 as? NSPanel })
                .first(where: { $0.contentView is MacroPadView }),
              let view = panel.contentView as? MacroPadView else { print("NO PANEL"); finish(1) }
        func report(_ tag: String) {
            let f = panel.frame
            let side = f.midX < vf.midX ? "LEFT" : "RIGHT"
            print("\(tag): origin=(\(Int(f.minX)),\(Int(f.minY))) size=\(Int(f.width))x\(Int(f.height)) \(side)  [vf x \(Int(vf.minX))…\(Int(vf.maxX))]")
        }
        func synth(_ type: NSEvent.EventType, at pView: NSPoint) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: view.convert(pView, to: nil), modifierFlags: [],
                               timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: panel.windowNumber, context: nil,
                               eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        // Header "–" center in flipped view coords (width 220: x = 220-10-62+9).
        func clickMinimize() { view.mouseDown(with: synth(.leftMouseDown, at: NSPoint(x: 157, y: 21))); pump() }
        func hoverStrip() { view.mouseMoved(with: synth(.mouseMoved, at: NSPoint(x: 14, y: 14))); pump() }
        func leave() { view.mouseExited(with: synth(.mouseMoved, at: NSPoint(x: -30, y: -30))); pump() }
        report("1 present (expect RIGHT spawn)")

        // 2: drop in the LEFT-EDGE DEAD ZONE (midway between topLeft and midLeft
        // anchors) — is there a snap, and where does mini go?
        var size = panel.frame.size
        let deadY = ((vf.midY - size.height / 2) + (vf.maxY - 12 - size.height)) / 2
        panel.setFrame(NSRect(origin: NSPoint(x: vf.minX + 14, y: deadY), size: size), display: true)
        pad.snapAfterDrag(); pump()
        report("2 drop left dead-zone + snap")
        clickMinimize()
        report("3 minimize after dead-zone drop (expect LEFT)")
        hoverStrip()
        report("4 hover-peek (expect LEFT)")
        clickMinimize()   // □ while peeking → pin full
        report("5 pin full")

        // 6: drop EXACTLY on the midLeft anchor, snap, minimize.
        size = panel.frame.size
        panel.setFrame(NSRect(origin: NSPoint(x: vf.minX + 12, y: vf.midY - size.height / 2),
                              size: size), display: true)
        pad.snapAfterDrag(); pump()
        report("6 drop at midLeft anchor + snap")
        clickMinimize()
        report("7 minimize while docked LEFT (expect LEFT)")
        hoverStrip()
        report("8 hover-peek while docked (expect LEFT)")
        leave()
        report("9 mouse-exit re-collapse (expect LEFT)")
        hoverStrip(); clickMinimize()
        report("10 pin full again")

        // 11: small adjust-drag near the RIGHT spawn (12px from midRight) —
        // does an accidental micro-drag silently dock midRight?
        size = panel.frame.size
        panel.setFrame(NSRect(origin: NSPoint(x: vf.maxX - size.width - 24, y: vf.midY - size.height / 2),
                              size: size), display: true)
        pad.snapAfterDrag(); pump()
        report("11 micro-drag near right spawn + snap")
        // 12: now drag LEFT into the dead zone (user 'moves it to the left').
        panel.setFrame(NSRect(origin: NSPoint(x: vf.minX + 14, y: deadY), size: size), display: true)
        pad.snapAfterDrag(); pump()
        report("12 drag to left dead-zone + snap")
        clickMinimize()
        report("13 minimize (expect LEFT)")

        // 14: REAL synthetic drag through the manual-drag path (mouseDown →
        // mouseDragged → mouseUp on the view) onto the midLeft anchor —
        // exercises overlay show/update/hide + snap + persistence.
        hoverStrip(); clickMinimize()   // back to pinned full
        size = panel.frame.size
        let grabView = NSPoint(x: 110, y: size.height - 12)   // footer empty spot
        view.mouseDown(with: synth(.leftMouseDown, at: grabView))
        let grabWin = view.convert(grabView, to: nil)
        let target = NSPoint(x: vf.minX + 20, y: vf.midY - size.height / 2 + 30)  // near midLeft, within 96
        let o = panel.frame.origin
        let dragLoc = NSPoint(x: grabWin.x + target.x - o.x, y: grabWin.y + target.y - o.y)
        view.mouseDragged(with: NSEvent.mouseEvent(with: .leftMouseDragged, location: dragLoc,
                                                   modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                   windowNumber: panel.windowNumber, context: nil,
                                                   eventNumber: 0, clickCount: 1, pressure: 1)!)
        pump(0.1)
        let canvas = PadDock.Field(screen: screen).canvas
        let overlayUp = app.windows.contains { $0.ignoresMouseEvents && $0.frame == canvas }
        print("14 mid-drag: overlay \(overlayUp ? "VISIBLE" : "MISSING (expected VISIBLE)")")
        view.mouseUp(with: NSEvent.mouseEvent(with: .leftMouseUp, location: dragLoc,
                                              modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: panel.windowNumber, context: nil,
                                              eventNumber: 0, clickCount: 1, pressure: 1)!)
        pump()
        report("15 dropped near midLeft via real drag path (expect snap to x=12)")
        let overlayGone = !app.windows.contains { $0.ignoresMouseEvents && $0.frame == canvas && $0.isVisible }
        print("16 after drop: overlay \(overlayGone ? "hidden" : "STILL UP (expected hidden)")")

        // 17-19: the notch is NOT a pad berth any more — NotchStrip owns the
        // housing. A pad aimed at each retired berth must land on an ordinary
        // anchor instead of on top of the strip.
        let field = PadDock.Field(screen: screen)
        let offered = PadDock.anchors(in: field)
        print("   screen frame=\(screen.frame) visible=\(vf) notch=\(field.notch) hasNotch=\(field.hasNotch)")
        print("   anchors offered: \(offered.map(\.rawValue).joined(separator: ", "))")
        print("17 no notch anchor is offered: \(offered.contains(where: \.isNotch) ? "FAIL" : "PASS") · " +
              "topMid restored on a notched display: \(offered.contains(.topMid) ? "PASS" : "FAIL")")

        for (tag, retired) in [("18 aim at the old left shoulder", PadDock.notchLeft),
                               ("19 aim at the old shelf", PadDock.notchBelow)] {
            size = panel.frame.size   // still pinned full from step 14
            let aim = retired.origin(for: size, in: field)
            panel.setFrame(NSRect(origin: aim, size: size), display: true)
            pad.snapAfterDrag(); pump(0.3)
            report(tag)
            let landed = offered.first { anchor in
                let o = anchor.origin(for: panel.frame.size, in: field)
                return abs(panel.frame.minX - o.x) < 1 && abs(panel.frame.minY - o.y) < 1
            }
            // Free-floating is a fine outcome too — what must NEVER happen is
            // the pad coming to rest inside the housing band, where it would
            // sit on top of the strip.
            let inBand = panel.frame.maxY > field.notch.minY
            print("   landed on \(landed?.rawValue ?? "free-float") · clear of the housing band: " +
                  "\(inBand ? "FAIL" : "PASS")")
        }

        // 20: collapsed, the pad is a plain vertical column again — the notch
        // strip took the horizontal flanking layout with it.
        clickMinimize(); pump(0.3)
        report("20 minimized")
        let strip = panel.frame
        let lights = view.buttonCount
        print("   \(lights) light(s) · vertical column: " +
              "\(lights < 2 ? "n/a (a single light is square)" : (strip.height > strip.width ? "PASS" : "FAIL"))")

        // 21: restart simulation — a FRESH MacroPad instance restores the dock
        // from pad-placement.json.
        pad.dismiss(); pump()
        let pad2 = MacroPad()
        pad2.present(profiles: [profile], dark: true, screen: screen, hotkeyName: "test",
                     frontApp: front, onAction: { _, _ in })
        pump()
        if let panel2 = app.windows.compactMap({ $0 as? NSPanel })
            .first(where: { $0.contentView is MacroPadView && $0.isVisible }) {
            let f = panel2.frame
            print("21 fresh instance after restart: origin=(\(Int(f.minX)),\(Int(f.minY))) " +
                  "clear of the housing band: \(f.maxY > field.notch.minY ? "FAIL" : "PASS")")
        } else {
            print("21 fresh instance: NO PANEL")
        }
        pad2.dismiss()
        finish(0)
    }

case "macropad-summon-test":
    // Summon (hold + three-finger tap) geometry + persistence harness: presents
    // a REAL pad summoned at a fake cursor point, then walks summon-from-dock,
    // send-home via the header "–", drag-ends-summon, edge flipping, and the
    // no-collapse-on-mouse-exit guard — asserting after every step that the
    // saved berth in pad-placement.json never changes except its open flag.
    // No trackpad needed. Backs up / restores the user's live placement file.
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let placementURL = Config.appSupportDir.appendingPathComponent("pad-placement.json")
        let placementBackup = try? Data(contentsOf: placementURL)
        var failures = 0
        func finish() -> Never {
            if let placementBackup { try? placementBackup.write(to: placementURL, options: .atomic) }
            else { try? FileManager.default.removeItem(at: placementURL) }
            print(failures == 0 ? "ALL GREEN" : "\(failures) FAILURE(S)")
            exit(failures == 0 ? 0 : 1)
        }
        func check(_ ok: Bool, _ what: String) {
            if !ok { failures += 1 }
            print("  [\(ok ? "ok" : "FAIL")] \(what)")
        }
        let front = [NSWorkspace.shared.frontmostApplication]
            .compactMap { $0 }
            .first { $0.bundleIdentifier != "com.grc.whisper" }
            ?? NSWorkspace.shared.runningApplications.first {
                $0.activationPolicy == .regular && $0.bundleIdentifier != "com.grc.whisper"
            }
        let buttons = ["Invoices", "Projects", "Receipts", "Travel", "Archive"]
            .map { Config.MacroButton(title: $0, chord: "cmd+shift+m", text: $0, pressReturn: true) }
        let profile = Config.MacroProfile(bundleID: front?.bundleIdentifier ?? "com.apple.finder",
                                          name: front?.localizedName ?? "Finder", buttons: buttons)
        guard let screen = NSScreen.main else { print("no screen"); finish() }
        let vf = screen.visibleFrame
        func pump(_ s: Double = 0.25) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
        func saved() -> PadPlacement? { PadPlacement.load("macro") }
        func describe(_ p: PadPlacement?) -> String {
            guard let p else { return "(none)" }
            return "anchor=\(p.anchor?.rawValue ?? "nil") x=\(p.x.map { Int($0) }.map(String.init) ?? "nil") y=\(p.y.map { Int($0) }.map(String.init) ?? "nil") mini=\(p.mini ?? false) open=\(p.open ?? false)"
        }
        // The home record may legitimately carry the strip's x/y beside its
        // anchor (a normal open persists the frame) — the invariant is that a
        // summon changes NOTHING but the open flag.
        func homeUnchanged(_ tag: String, since before: PadPlacement?, expectOpen: Bool) {
            let p = saved()
            let same = p?.anchor == before?.anchor && p?.x == before?.x && p?.y == before?.y
                && (p?.mini ?? false) == (before?.mini ?? false)
            check(same && p?.open == expectOpen,
                  "\(tag): saved berth intact (\(describe(p))) vs before (\(describe(before)))")
        }
        func panelFor(_ pad: MacroPad) -> (NSPanel, MacroPadView)? {
            guard let panel = app.windows.compactMap({ $0 as? NSPanel })
                    .first(where: { $0.contentView is MacroPadView && $0.isVisible }),
                  let view = panel.contentView as? MacroPadView else { return nil }
            return (panel, view)
        }
        func frameStr(_ f: NSRect) -> String { "origin=(\(Int(f.minX)),\(Int(f.minY))) size=\(Int(f.width))x\(Int(f.height))" }
        func besideCursor(_ f: NSRect, _ c: NSPoint) -> Bool {
            let outside = !f.contains(c)
            let near = abs(f.minX - (c.x + 10)) < 1 && abs(f.maxY - (c.y - 10)) < 1
            return outside && near
        }

        // Seed the user's real-world state: docked mid-left, mini strip, closed.
        PadPlacement.save("macro", anchor: .midLeft, topLeft: nil, mini: true, open: false)
        let seeded = saved()
        var summonEvents: [Bool] = []

        // 1: summon from CLOSED at a mid-screen cursor.
        let cursor = NSPoint(x: vf.midX, y: vf.midY)
        let pad = MacroPad()
        pad.onSummonChanged = { summonEvents.append($0) }
        pad.present(profiles: [profile], dark: true, screen: screen, hotkeyName: "test",
                    frontApp: front, at: cursor, onAction: { _, _ in })
        pump()
        guard let (panel, view) = panelFor(pad) else { print("NO PANEL"); finish() }
        print("1 summon from closed: \(frameStr(panel.frame)) cursor=(\(Int(cursor.x)),\(Int(cursor.y)))")
        check(pad.isSummoned, "1: isSummoned")
        check(summonEvents == [true], "1: onSummonChanged fired true once (\(summonEvents))")
        check(besideCursor(panel.frame, cursor), "1: pad beside the cursor, cursor outside it")
        check(panel.frame.width >= 200 && panel.frame.height > 100, "1: full pad, not a strip")
        check(view.buttonCount == 5, "1: five buttons rendered (\(view.buttonCount))")
        homeUnchanged("1", since: seeded, expectOpen: true)

        // 2: mouse-exit must NOT collapse a summoned pad (mini is preferred).
        let sizeBefore = panel.frame.size
        view.mouseExited(with: NSEvent.mouseEvent(with: .mouseMoved, location: NSPoint(x: -30, y: -30),
                                                  modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: panel.windowNumber, context: nil,
                                                  eventNumber: 0, clickCount: 1, pressure: 1)!)
        pump()
        check(panel.frame.size == sizeBefore, "2: no collapse on mouse-exit while summoned")

        // 3: an app switch re-renders (an app with no profile = the short empty
        // pad) — the summoned TOP-LEFT must hold while the height changes.
        let f3 = panel.frame
        pad.frontmostChanged(bundleID: "com.example.other", name: "Other")
        pump()
        check(abs(panel.frame.minX - f3.minX) < 1 && abs(panel.frame.maxY - f3.maxY) < 1,
              "3: summoned top-left holds across an app switch (\(frameStr(panel.frame)))")
        pad.frontmostChanged(bundleID: profile.bundleID, name: profile.name)
        pump()

        // 4: dismiss — home untouched, open=false, summon cleared.
        pad.dismiss(); pump()
        check(!pad.isSummoned, "4: summon cleared on dismiss")
        check(summonEvents == [true, false], "4: onSummonChanged fired false (\(summonEvents))")
        homeUnchanged("4", since: seeded, expectOpen: false)

        // 5: normal open → must land on the mid-left berth as the strip.
        pad.present(profiles: [profile], dark: true, screen: screen, hotkeyName: "test",
                    frontApp: front, onAction: { _, _ in })
        pump()
        guard let (panel5, view5) = panelFor(pad) else { print("NO PANEL (5)"); finish() }
        print("5 normal open: \(frameStr(panel5.frame))")
        check(abs(panel5.frame.minX - (vf.minX + 12)) < 1 && panel5.frame.width < 60, "5: docked mid-left as a strip")
        check(!pad.isSummoned, "5: not summoned")
        let docked = saved()

        // 6: summon the DOCKED pad to a cursor → full pad beside it, berth intact.
        let cursor6 = NSPoint(x: vf.midX + 100, y: vf.midY - 80)
        pad.summon(to: cursor6, on: screen); pump()
        print("6 summon from dock: \(frameStr(panel5.frame))")
        check(pad.isSummoned && besideCursor(panel5.frame, cursor6), "6: full pad beside the cursor")
        check(panel5.frame.width >= 200, "6: full pad, not a strip")
        homeUnchanged("6", since: docked, expectOpen: true)

        // 7: header "–" while summoned = send it home (strip on the berth).
        func synth(_ type: NSEvent.EventType, at pView: NSPoint) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: view5.convert(pView, to: nil), modifierFlags: [],
                               timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: panel5.windowNumber, context: nil,
                               eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        view5.mouseDown(with: synth(.leftMouseDown, at: NSPoint(x: 157, y: 21))); pump()
        print("7 after header –: \(frameStr(panel5.frame))")
        check(!pad.isSummoned, "7: summon ended by –")
        check(abs(panel5.frame.minX - (vf.minX + 12)) < 1 && panel5.frame.width < 60, "7: back on the mid-left berth as the strip")
        homeUnchanged("7", since: docked, expectOpen: true)

        // 8: summon again, then a REAL drag (mouseDown → dragged → up) to the
        // right half — the drag ends the summon and becomes the new placement;
        // a following app switch must not teleport it anywhere.
        pad.summon(to: cursor6, on: screen); pump()
        let grabView = NSPoint(x: 110, y: panel5.frame.height - 12)
        view5.mouseDown(with: synth(.leftMouseDown, at: grabView))
        let grabWin = view5.convert(grabView, to: nil)
        let target = NSPoint(x: vf.midX + 300, y: vf.midY - 200)
        let o = panel5.frame.origin
        let dragLoc = NSPoint(x: grabWin.x + target.x - o.x, y: grabWin.y + target.y - o.y)
        let drag = NSEvent.mouseEvent(with: .leftMouseDragged, location: dragLoc, modifierFlags: [],
                                      timestamp: ProcessInfo.processInfo.systemUptime,
                                      windowNumber: panel5.windowNumber, context: nil,
                                      eventNumber: 0, clickCount: 1, pressure: 1)!
        view5.mouseDragged(with: drag); pump(0.1)
        view5.mouseUp(with: NSEvent.mouseEvent(with: .leftMouseUp, location: dragLoc, modifierFlags: [],
                                               timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: panel5.windowNumber, context: nil,
                                               eventNumber: 0, clickCount: 1, pressure: 1)!)
        pump()
        print("8 after drag: \(frameStr(panel5.frame)) saved: \(describe(saved()))")
        check(!pad.isSummoned, "8: drag ended the summon")
        let f8 = panel5.frame
        let p8 = saved()
        check(p8?.anchor != .midLeft, "8: placement is no longer the mid-left berth (explicit drag wins)")
        pad.frontmostChanged(bundleID: "com.example.other", name: "Other"); pump()
        pad.frontmostChanged(bundleID: profile.bundleID, name: profile.name); pump()
        check(abs(panel5.frame.minX - f8.minX) < 1 && abs(panel5.frame.maxY - f8.maxY) < 1,
              "8: no teleport after an app switch (\(frameStr(panel5.frame)))")

        // 9: cursor in the bottom-right corner → pad flips left/up and stays on-screen.
        let corner = NSPoint(x: vf.maxX - 4, y: vf.minY + 4)
        pad.summon(to: corner, on: screen); pump()
        print("9 corner summon: \(frameStr(panel5.frame))")
        check(vf.contains(panel5.frame), "9: pad fully on-screen")
        check(!panel5.frame.contains(corner), "9: cursor outside the pad")
        pad.dismiss(); pump()

        // 10: FIRE-ONCE from a CLOSED pad — click button 1 → the macro fires
        // and the pad is gone again (it was closed before the summon).
        var fired: [String] = []
        pad.present(profiles: [profile], dark: true, screen: screen, hotkeyName: "test",
                    frontApp: front, at: cursor, onAction: { b, _ in fired.append(b.title) })
        pump()
        guard let (panel10, view10) = panelFor(pad) else { print("NO PANEL (10)"); finish() }
        func click(_ v: MacroPadView, _ p: NSPanel, at pView: NSPoint) {
            v.mouseDown(with: NSEvent.mouseEvent(with: .leftMouseDown, location: v.convert(pView, to: nil),
                                                 modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: p.windowNumber, context: nil,
                                                 eventNumber: 0, clickCount: 1, pressure: 1)!)
        }
        click(view10, panel10, at: NSPoint(x: 110, y: 55))   // button 1 center (flipped view coords)
        pump(0.5)
        check(fired == ["Invoices"], "10: button fired (\(fired))")
        check(!pad.isVisible && !pad.isSummoned, "10: pad gone after the fire (it was closed before the summon)")
        check(saved()?.open == false, "10: saved open=false (\(describe(saved())))")

        // 11: FIRE-ONCE from a DOCKED pad — open normally (strip on the berth),
        // summon, click button 2 → the pad returns to the berth as the strip.
        pad.present(profiles: [profile], dark: true, screen: screen, hotkeyName: "test",
                    frontApp: front, onAction: { b, _ in fired.append(b.title) })
        pump()
        let dockedAgain = saved()
        pad.summon(to: cursor6, on: screen); pump()
        guard let (panel11, view11) = panelFor(pad) else { print("NO PANEL (11)"); finish() }
        check(pad.isSummoned && panel11.frame.width >= 200, "11: summoned full pad from the dock")
        click(view11, panel11, at: NSPoint(x: 110, y: 90))   // button 2 center
        pump(0.5)
        check(fired == ["Invoices", "Projects"], "11: second button fired (\(fired))")
        check(pad.isVisible && !pad.isSummoned, "11: pad still open, summon ended")
        // Home is whatever the record says — after step 8 that is the dragged
        // free-float spot, not the mid-left berth.
        let homeX = dockedAgain?.x ?? (vf.minX + 12)
        check(abs(panel11.frame.minX - homeX) < 1 && panel11.frame.width < 60,
              "11: back home as the strip (\(frameStr(panel11.frame)) vs home x=\(Int(homeX)))")
        homeUnchanged("11", since: dockedAgain, expectOpen: true)

        // 12: endSummon() (what plain Esc / click-away / a second tap call)
        // on a docked-then-summoned pad also returns it home, not away.
        pad.summon(to: cursor6, on: screen); pump()
        pad.endSummon(); pump()
        check(pad.isVisible && !pad.isSummoned && panel11.frame.width < 60, "12: endSummon on a borrowed pad sends it home")
        pad.dismiss(); pump()
        finish()
    }

case "macropad-columns-test":
    // Columns harness: a REAL pad with the user's Outlook shape (6 folder
    // moves + Delete + Archive-as-move-in-Actions + Flag) — asserts the
    // side-by-side geometry, that flat indices survive (digits, clicks), the
    // Move search box's commit path, a custom group column, the single-
    // column fallback, the mini strip, and the folders-box round trip / merge
    // that must keep Delete on its digit. Backs up/restores pad-placement.json.
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let placementURL = Config.appSupportDir.appendingPathComponent("pad-placement.json")
        let placementBackup = try? Data(contentsOf: placementURL)
        var failures = 0
        func finish() -> Never {
            if let placementBackup { try? placementBackup.write(to: placementURL, options: .atomic) }
            else { try? FileManager.default.removeItem(at: placementURL) }
            print(failures == 0 ? "ALL GREEN" : "\(failures) FAILURE(S)")
            exit(failures == 0 ? 0 : 1)
        }
        func check(_ ok: Bool, _ what: String) {
            if !ok { failures += 1 }
            print("  [\(ok ? "ok" : "FAIL")] \(what)")
        }
        func pump(_ s: Double = 0.25) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
        let front = [NSWorkspace.shared.frontmostApplication]
            .compactMap { $0 }
            .first { $0.bundleIdentifier != "com.grc.whisper" }
            ?? NSWorkspace.shared.runningApplications.first {
                $0.activationPolicy == .regular && $0.bundleIdentifier != "com.grc.whisper"
            }
        let move = Config.MacroButton.moveMenuPath
        let folders = ["APS", "NJAW", "KYAW", "0_Actions", "MWS", "RFP"]
            .map { Config.MacroButton(title: $0, text: $0, pressReturn: true, menuPath: move) }
        let outlookShape = folders + [
            Config.MacroButton(title: "Delete", chord: "delete"),
            Config.MacroButton(title: "Archive", text: "archive", pressReturn: true, menuPath: move, group: "Actions"),
            Config.MacroButton(title: "Flag", chord: "ctrl+1"),
        ]
        let bundleID = front?.bundleIdentifier ?? "com.apple.finder"
        func profile(_ buttons: [Config.MacroButton]) -> Config.MacroProfile {
            Config.MacroProfile(bundleID: bundleID, name: front?.localizedName ?? "Finder", buttons: buttons)
        }
        guard let screen = NSScreen.main else { print("no screen"); finish() }
        PadPlacement.save("macro", anchor: nil, topLeft: nil, mini: false, open: false)

        // 1: grouping helper on the user's shape.
        let grouped = PadColumns.columns(for: outlookShape)
        check(grouped.columns.map(\.title) == ["Favorites", "Actions"], "1: columns \(grouped.columns.map(\.title))")
        check(grouped.columns[0].indices == [0, 1, 2, 3, 4, 5], "1: Favorites = flat 0…5")
        check(grouped.columns[1].indices == [6, 7, 8], "1: Actions = flat 6,7,8 (Archive overridden into Actions)")
        check(grouped.moveSearch, "1: Move search offered")

        // 2: real pad, geometry.
        var fired: [Config.MacroButton] = []
        let pad = MacroPad()
        pad.present(profiles: [profile(outlookShape)], dark: true, screen: screen, hotkeyName: "test",
                    frontApp: front, onAction: { b, _ in fired.append(b) })
        pump()
        guard let panel = app.windows.compactMap({ $0 as? NSPanel })
                .first(where: { $0.contentView is MacroPadView && $0.isVisible }),
              let view = panel.contentView as? MacroPadView else { print("NO PANEL"); finish() }
        print("2 pad: size=\(Int(panel.frame.width))x\(Int(panel.frame.height))")
        check(Int(panel.frame.width) == 486, "2: width 486 (three 150-pt columns)")
        check(view.buttonCount == 9, "2: nine buttons")
        check(view.columnTitles == ["Favorites", "Actions"], "2: view columns \(view.columnTitles)")
        let b1 = view.buttonFrame(1), b6 = view.buttonFrame(6), b7 = view.buttonFrame(7)
        check(b1.minX == 10 && b6.minX == 168 && b7.minX == 168, "2: Favorites at x=10, Actions at x=168 (\(Int(b1.minX)),\(Int(b6.minX)))")
        check(b6.minY == b1.minY - 35 && b7.minY == b1.minY, "2: rows align across columns")
        check(view.searchFieldVisible && Int(view.searchFieldFrame.minX) == 326, "2: search box in the third column (x=\(Int(view.searchFieldFrame.minX)))")

        // 3: direct clicks fire FLAT indices.
        func click(_ pView: NSPoint) {
            view.mouseDown(with: NSEvent.mouseEvent(with: .leftMouseDown, location: view.convert(pView, to: nil),
                                                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                    windowNumber: panel.windowNumber, context: nil,
                                                    eventNumber: 0, clickCount: 1, pressure: 1)!)
            pump(0.1)
        }
        click(NSPoint(x: b1.midX, y: b1.midY))
        click(NSPoint(x: b6.midX, y: b6.midY))
        click(NSPoint(x: b7.midX, y: b7.midY))
        check(fired.map(\.title) == ["NJAW", "Delete", "Archive"], "3: clicks fired \(fired.map(\.title))")
        // A direct call at the search box must neither fire nor start a drag.
        let before = panel.frame.origin
        click(NSPoint(x: view.searchFieldFrame.midX, y: view.searchFieldFrame.midY))
        check(fired.count == 3 && panel.frame.origin == before, "3: click on the search box is inert for the view")

        // 4: search commit → a synthetic Move button; box cleared.
        view.submitSearch("  proj ")
        pump(0.1)
        check(fired.count == 4 && fired.last?.text == "proj" && fired.last?.menuPath == move
              && fired.last?.pressReturn == true, "4: search fired Move to 'proj' (\(fired.last?.title ?? "-"))")
        check(view.searchText.isEmpty, "4: box cleared after submit")
        view.submitSearch("   ")
        pump(0.1)
        check(fired.count == 4, "4: blank submit fires nothing")

        // 5: a custom group makes its own column after the two built-ins.
        var custom = outlookShape
        custom[2].group = "Later"
        pad.update(enabled: true, profiles: [profile(custom)], dark: true)
        pump()
        check(view.columnTitles == ["Favorites", "Actions", "Later"] && Int(panel.frame.width) == 644,
              "5: custom column (\(view.columnTitles), width \(Int(panel.frame.width)))")
        check(view.buttonFrame(2).minX == 326, "5: KYAW moved to the Later column, still flat index 2")

        // 6: single group + no Move = today's pad.
        let teams = [Config.MacroButton(title: "Mute/Unmute", chord: "cmd+shift+m"),
                     Config.MacroButton(title: "Share", chord: "cmd+shift+e")]
        pad.update(enabled: true, profiles: [profile(teams)], dark: true)
        pump()
        check(Int(panel.frame.width) == 220 && !view.searchFieldVisible && view.columnTitles == ["Actions"],
              "6: single-column fallback (width \(Int(panel.frame.width)), box hidden)")

        // 7: mini strip is untouched by columns.
        pad.update(enabled: true, profiles: [profile(outlookShape)], dark: true)
        pump()
        let full = panel.frame.size
        view.mouseDown(with: NSEvent.mouseEvent(with: .leftMouseDown, location: view.convert(NSPoint(x: full.width - 10 - 62 + 9, y: 21), to: nil),
                                                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: panel.windowNumber, context: nil,
                                                eventNumber: 0, clickCount: 1, pressure: 1)!)
        pump()
        check(panel.frame.width < 40 && view.buttonCount == 9 && !view.searchFieldVisible,
              "7: strip = 9 squares, box hidden (\(Int(panel.frame.width))x\(Int(panel.frame.height)))")
        pad.dismiss(); pump()

        // 8: folders-box round trip + merge keeps Delete on digit 7.
        let text = SettingsWindowController.macroFoldersText(for: profile(outlookShape))
        print("8 quick-box:\n" + text.split(separator: "\n").map { "     " + $0 }.joined(separator: "\n"))
        check(!text.hasPrefix("Favorites:") && text.contains("\nActions:\nArchive"),
              "8: plain Favorites run, Actions: header before Archive")
        let parsed = SettingsWindowController.macroFolderButtons(from: text)
        check(parsed.map(\.title) == ["APS", "NJAW", "KYAW", "0_Actions", "MWS", "RFP", "Archive"]
              && parsed.map(\.group) == ["", "", "", "", "", "", "Actions"], "8: parse round-trips titles + canonical groups")
        let merged = SettingsWindowController.mergeFolderButtons(parsed, into: outlookShape)
        check(merged.map(\.title) == outlookShape.map(\.title), "8: no-op merge keeps every slot (\(merged.map(\.title)))")
        let edited = SettingsWindowController.macroFolderButtons(from: "Favorites:\nAPS\nNJAW\nKYAW\n0_Actions\nMWS\nRFP\nRFP2\nActions:\nArchive")
        let merged2 = SettingsWindowController.mergeFolderButtons(edited, into: outlookShape)
        check(merged2.map(\.title) == ["APS", "NJAW", "KYAW", "0_Actions", "MWS", "RFP", "Delete", "Archive", "Flag", "RFP2"],
              "8: a new folder appends; Delete/Archive/Flag keep their digits (\(merged2.map(\.title)))")
        let renamed = SettingsWindowController.macroFolderButtons(from: "APS\nNJAW\nKYAW\n0_Actions\nMWS\nRFPs | rfp\nActions:\nArchive")
        let merged3 = SettingsWindowController.mergeFolderButtons(renamed, into: outlookShape)
        check(merged3.map(\.title) == ["APS", "NJAW", "KYAW", "0_Actions", "MWS", "RFPs", "Delete", "Archive", "Flag"]
              && merged3[5].keywords == "rfp", "8: a rename keeps its slot and takes the new keywords (\(merged3.map(\.title)))")
        let removed = SettingsWindowController.macroFolderButtons(from: "APS\nNJAW\nActions:\nArchive")
        let merged4 = SettingsWindowController.mergeFolderButtons(removed, into: outlookShape)
        check(merged4.map(\.title) == ["APS", "NJAW", "Delete", "Archive", "Flag"], "8: removed folders vacate, the rest close up (\(merged4.map(\.title)))")
        let typedFav = SettingsWindowController.macroFolderButtons(from: "Favorites:\nAPS")
        check(typedFav.first?.group == "", "8: a typed 'Favorites:' header canonicalizes to blank")
        finish()
    }

case "recording-badge-preview":
    // Offscreen render of the ● 0:12 screen-recording badge (hold + F).
    let out = args.count >= 2 ? args[1] : "recording-badge-preview.png"
    let dark = !args.contains("light")
    MainActor.assumeIsolated {
        let v = RecordingBadgeView(dark: dark)
        v.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        v.saving = args.contains("saving")
        v.elapsed = 754
        v.frame = NSRect(origin: .zero, size: RecordingBadgeView.size)
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { exit(1) }
        v.cacheDisplay(in: v.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: out)); print("wrote \(out)")
        }
    }

case "regionpicker-preview":
    // Offscreen render of the hold + F area picker (with a sample selection
    // unless "empty").
    let out = args.count >= 2 ? args[1] : "regionpicker-preview.png"
    let dark = !args.contains("light")
    MainActor.assumeIsolated {
        let v = RegionPickView(dark: dark)
        v.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        v.frame = NSRect(x: 0, y: 0, width: 900, height: 560)
        if !args.contains("empty") { v.previewSelect(NSPoint(x: 180, y: 120), NSPoint(x: 700, y: 420)) }
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { exit(1) }
        v.cacheDisplay(in: v.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: out)); print("wrote \(out)")
        }
    }

case "record-test":
    // Headless check of the recorder's process path (no picker): record a
    // fixed area for N seconds, stop the way hold + F does, validate the movie.
    //   record-test x,y,w,h [seconds] [mic]     (Cocoa coords on the main screen)
    guard args.count >= 2 else { print("usage: record-test x,y,w,h [seconds] [mic]"); exit(2) }
    let nums = args[1].split(separator: ",").compactMap { Double($0) }
    guard nums.count == 4 else { print("bad rect — want x,y,w,h"); exit(2) }
    let seconds = args.count >= 3 ? (Double(args[2]) ?? 3) : 3
    let mic = args.contains("mic")
    _ = NSApplication.shared
    MainActor.assumeIsolated {
        let rec = ScreenRecorder()
        var outcome: String?
        rec.onSaved = { url, secs in
            let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int ?? 0
            outcome = "saved \(url.path) bytes=\(bytes) seconds=\(Int(secs))"
        }
        rec.onFailed = { outcome = "failed: \($0)" }
        guard let screen = NSScreen.main else { print("no screen"); exit(1) }
        rec.start(region: NSRect(x: nums[0], y: nums[1], width: nums[2], height: nums[3]),
                  screen: screen, mic: mic, dark: true)
        let badge = rec.badgeFrame.map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))×\(Int($0.height))" } ?? "none"
        print("phase=\(rec.phase) badge=\(badge) badgeHiddenFromCapture=\(rec.badgeExcludedFromCapture)")
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        rec.stop()
        let deadline = Date().addingTimeInterval(15)
        while outcome == nil && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
        print(outcome ?? "timeout: recorder never reported")
        exit(outcome?.hasPrefix("saved") == true ? 0 : 1)
    }

case "record-recover-test":
    // Headless check of the orphan reaper: runs recoverOrphan() against the
    // recording-in-progress.json in the app support folder and reports.
    _ = NSApplication.shared
    MainActor.assumeIsolated {
        let rec = ScreenRecorder()
        var outcome: String?
        rec.onRecovered = { url in
            let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int ?? 0
            outcome = "recovered \(url.path) bytes=\(bytes)"
        }
        rec.recoverOrphan()
        let deadline = Date().addingTimeInterval(12)
        while outcome == nil && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
        print(outcome ?? "nothing recovered")
        exit(outcome == nil ? 1 : 0)
    }

case "cheatsheet-preview":
    // Offscreen render of the hold+Q hotkey cheat sheet.
    let out = args.count >= 2 ? args[1] : "cheatsheet-preview.png"
    let dark = !args.contains("light")
    MainActor.assumeIsolated {
        let v = HotkeyCheatSheetView(dark: dark, hotkeyName: "Option + Shift",
                                     connections: [(key: "N", name: "Todo")])
        v.frame = NSRect(origin: .zero, size: v.fittingSize)
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { exit(1) }
        v.cacheDisplay(in: v.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: out)); print("wrote \(out)")
        }
    }

case "powerring-preview":
    // Offscreen render of the Power Ring (default slots, third slot hovered).
    let out = args.count >= 2 ? args[1] : "powerring-preview.png"
    let dark = !args.contains("light")
    MainActor.assumeIsolated {
        let actions: [PowerRing.Action] = PowerRingCatalog.defaultSlots.compactMap { id in
            PowerRingCatalog.entry(id).map { .init(glyph: $0.glyph, title: $0.title) {} }
        }
        let v = PowerRingView(actions: actions, dark: dark)
        v.frame = NSRect(origin: .zero, size: PowerRingView.canvas)
        v.previewState(hover: 2)
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { exit(1) }
        v.cacheDisplay(in: v.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: out)); print("wrote \(out)")
        }
    }

case "trackpad-tap-test":
    // Probe for the three-finger-tap summon: runs the detector standalone (no
    // hotkey gating) and prints contact-count transitions + TAP lines, plus
    // every mouse-button event the system emits meanwhile through a pass-
    // through CGEventTap (Accessibility, which a trusted terminal passes
    // down) — so we can see whether Three-Finger Drag turns a quick tap into
    // a synthetic click, and whether that click lands before or after TAP.
    let seconds = args.count >= 2 ? Double(args[1]) ?? 20 : 20
    // Trailing digits pick which contact counts count as a tap, so a bare
    // four- or five-finger trigger can be tried against the system's own
    // four-finger swipes / pinches before anything is wired to it.
    let probeFingers = Set(args.dropFirst(2).compactMap { Int($0) }.filter { (2...5).contains($0) })
    TapProbe.t0 = CFAbsoluteTimeGetCurrent()
    let probe = TrackpadTapDetector.probe()
    // Input Monitoring, not Accessibility, is what gates the multitouch
    // contact stream — and running the bundled binary FROM A TERMINAL
    // attributes the grant to the terminal, not to Power Tools, so this can
    // read false here while the real app works fine.
    print("AXIsProcessTrusted: \(AXIsProcessTrusted())  InputMonitoring: \(CGPreflightListenEventAccess())  MultitouchSupport: \(probe.available ? "loaded" : "MISSING")  devices: \(probe.devices)")
    // The menu-bar app registers the SAME MTDevice. Two live contact-frame
    // callbacks on one device is the first thing to rule out when the probe
    // sees nothing at all, so say so up front rather than let it look like a
    // detector bug.
    let others = NSRunningApplication.runningApplications(withBundleIdentifier: "com.grc.whisper")
        .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
    if !others.isEmpty {
        print("WARNING: Power Tools is already running (pid \(others.map { String($0.processIdentifier) }.joined(separator: ","))) — it holds the same multitouch device. Quit it if no frames appear below.")
    }
    let detector = TrackpadTapDetector()
    // Raw frames, before the hover filter: this is what separates "the pad
    // never reported 5 contacts" from "we filtered them out".
    var rawFrames = 0
    var lastRaw: (Int32, Int32) = (-1, -1)
    detector.onRawFrame = { n, state in
        rawFrames += 1
        guard (n, state) != lastRaw else { return }
        lastRaw = (n, state)
        let note = (n == 0 || (3...5).contains(state)) ? "" : "  <- filtered out (not touching)"
        print("\(TapProbe.stamp())  raw numTouches=\(n) state=\(state)\(note)")
    }
    detector.onContactChange = { n in print("\(TapProbe.stamp())  contacts=\(n)") }
    detector.onTap = { tap in
        let verdict = tap.travel <= HotkeyMonitor.bareSummonMaxTravel ? "tap" : "SWIPE — a bare gesture would reject this"
        print("\(TapProbe.stamp())  TAP (\(tap.fingers)-finger)  \(String(format: "%.2fs", tap.duration))  travel \(String(format: "%.3f", tap.travel))  peak speed \(String(format: "%.2f", tap.peakSpeed)) → \(verdict)")
    }
    if !probeFingers.isEmpty { detector.setTapCounts(probeFingers) }
    detector.update(enabled: true)
    let probeMask: CGEventMask =
        (1 << CGEventType.leftMouseDown.rawValue) | (1 << CGEventType.leftMouseUp.rawValue)
        | (1 << CGEventType.rightMouseDown.rawValue) | (1 << CGEventType.rightMouseUp.rawValue)
        | (1 << CGEventType.otherMouseDown.rawValue) | (1 << CGEventType.otherMouseUp.rawValue)
    if let tap = CGEvent.tapCreate(
        tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
        eventsOfInterest: probeMask,
        callback: { _, type, event, _ in
            print(TapProbe.line(type: type, event: event))
            return Unmanaged.passUnretained(event)
        },
        userInfo: nil
    ) {
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    } else {
        print("mouse tap unavailable (this process isn't Accessibility-trusted) — contact log only")
    }
    let watching = probeFingers.isEmpty ? "3" : probeFingers.sorted().map(String.init).joined(separator: "/")
    print("listening \(Int(seconds))s, tap counts \(watching) — do: taps · a Mission Control swipe · a Launchpad pinch · a Show Desktop spread")
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    detector.update(enabled: false)
    RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    if rawFrames == 0 {
        print("done — NO multitouch frames arrived at all. The device is delivering to someone else (quit Power Tools and rerun) or Input Monitoring is not granted to this terminal.")
    } else {
        print("done — \(rawFrames) raw frames seen")
    }

case "dockoverlay-preview":
    // Offscreen render of the drag-time dock-target overlay (fake 1440x900
    // screen, pad held near the midLeft anchor → left-mid marker lit + ghost).
    let out = args.count >= 2 ? args[1] : "dockoverlay-preview.png"
    let dark = !args.contains("light")
    MainActor.assumeIsolated {
        let field = PadDock.Field(visible: NSRect(x: 0, y: 0, width: 1440, height: 862),
                                  notch: NSRect(x: 610, y: 862, width: 220, height: 38))
        let v = PadDockOverlayView()
        v.frame = field.canvas
        v.configure(field: field, padFrame: NSRect(x: 30, y: 320, width: 220, height: 202), dark: dark)
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { exit(1) }
        v.cacheDisplay(in: v.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: out)); print("wrote \(out)")
        }
    }

case "notchcalendar-preview":
    // Offscreen render of the Calendar module (month grid, today ringed, the
    // date spelled out) on the housing black at the notch's body width.
    let out = args.count >= 2 ? args[1] : "notchcalendar-preview.png"
    MainActor.assumeIsolated {
        let host = NotchPreviewPlate(frame: NSRect(x: 0, y: 0, width: 660, height: 216))
        let v = CalendarModuleView(frame: host.bounds)
        host.addSubview(v)
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { exit(1) }
        host.cacheDisplay(in: host.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: out))
            print("wrote \(out) — calendar 660x216")
        }
    }

case "shot-hud-test":
    // hold+S used to photograph our own pill: captureScreenshot raised it and
    // `screencapture -i` then sat there for the whole drag with the HUD on
    // screen. Every self-initiated grab now goes through grabRegion(), which
    // hides the overlay first. This asserts that hide actually takes the window
    // off screen — checked against THIS process's windows only, so the user's
    // running copy of the app can't answer for it. No screencapture is spawned:
    // the point is the window's presence, and a real grab would seize the
    // screen with a crosshair.
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let overlay = OverlayPanel()
        var fails = 0
        func check(_ name: String, _ ok: Bool) {
            print("\(ok ? "PASS" : "FAIL") — \(name)")
            if !ok { fails += 1 }
        }
        func ownWindowsOnScreen() -> Int {
            let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
            return info.filter { ($0[kCGWindowOwnerPID as String] as? pid_t) == getpid() }.count
        }
        check("no HUD before the toast", ownWindowsOnScreen() == 0)
        overlay.showResult("Screenshot copied to clipboard")
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        check("the pill IS a real on-screen window (so a grab would photograph it)",
              ownWindowsOnScreen() >= 1)
        overlay.hide()
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        check("hide() — what grabRegion() calls — takes it off screen", ownWindowsOnScreen() == 0)
        print(fails == 0 ? "ALL PASS" : "\(fails) FAILED")
        exit(fails == 0 ? 0 : 1)
    }

case "image-shrink":
    // image-shrink <in> <out.png> [smaller|half|small] — the hold + P ▸ Image rows on a file.
    guard args.count >= 3, let data = FileManager.default.contents(atPath: args[1]) else {
        print("usage: image-shrink <in> <out.png> [smaller|half|small]"); exit(2)
    }
    let id = args.count >= 4 ? "img" + args[3] : "imgsmaller"
    guard let t = AdvancedPaste.transforms.first(where: { $0.id == id }), case .image(let r) = t.kind else { print("no row \(id)"); exit(2) }
    switch AdvancedPaste.resized(data, r) {
    case .image(let png, let w, let h):
        try? png.write(to: URL(fileURLWithPath: args[2]))
        print("\(t.title): \(ImageOps.info(data).map { "\($0.width)×\($0.height) \($0.bytes)B" } ?? "?") → \(w)×\(h) \(png.count)B")
    case .failure(let m): print(m); exit(1)
    default: exit(1)
    }

case "clean-links":
    // The Advanced Paste "Clean links" transform, on the command line — so the
    // tracker list can be checked against real URLs without a paste palette.
    let input = args.count >= 2 ? args[1] : ""
    print(TextOps.cleanLinks(input))

case "clean-links-test":
    var fails = 0
    func check(_ name: String, _ got: String, _ want: String) {
        let ok = got == want
        print("\(ok ? "PASS" : "FAIL") — \(name)")
        if !ok { print("    got  \(got)\n    want \(want)"); fails += 1 }
    }
    check("a share tracker goes", TextOps.cleanLinks("https://youtu.be/abc123?si=XyZ9"),
          "https://youtu.be/abc123")
    check("campaign junk goes, the real query stays",
          TextOps.cleanLinks("https://shop.example.com/p/42?variant=7&utm_source=news&fbclid=IwAR9"),
          "https://shop.example.com/p/42?variant=7")
    check("a link with nothing to strip is untouched",
          TextOps.cleanLinks("https://docs.example.com/guide?page=3"),
          "https://docs.example.com/guide?page=3")
    check("several links in a sentence",
          TextOps.cleanLinks("See https://a.com/x?utm_term=q and https://b.com/y?gclid=1 today"),
          "See https://a.com/x and https://b.com/y today")
    check("text with no links passes through", TextOps.cleanLinks("no links here"), "no links here")
    print(fails == 0 ? "ALL PASS" : "\(fails) FAILED")
    exit(fails == 0 ? 0 : 1)

case "uncolor-html":
    // "Formatted, no colors" on a saved HTML file (e.g. a dark-theme IDE copy):
    // prints the cleaned HTML, so it can be opened in a browser and compared.
    guard args.count >= 2, let html = try? String(contentsOfFile: args[1], encoding: .utf8) else {
        print("usage: uncolor-html <file.html>"); exit(2)
    }
    print(RichText.uncolorHTML(html))

case "uncolor-test":
    var fails = 0
    func check(_ name: String, _ ok: Bool) { print("\(ok ? "PASS" : "FAIL") — \(name)"); if !ok { fails += 1 } }
    let dark = "<meta charset='utf-8'><p style=\"color: rgb(204, 204, 204); font-size: 13px; background-color: rgb(31, 31, 31); text-decoration-color: initial;\">Set <b>color: blue</b> here <code style=\"color: rgb(208, 208, 208); background: none 0% 0% / auto repeat scroll padding-box border-box rgb(60, 60, 60); padding: 2px 4px;\">x.pdf</code></p>"
        + "<table style=\"border-collapse: collapse; color: rgb(204, 204, 204)\"><tr><td bgcolor=\"#1f1f1f\" style=\"border-color: rgb(69, 69, 69); border-style: solid; border-width: 1px;\"><font color=\"white\">Visited</font></td></tr></table>"
        + "<style>body { color: #ccc; background: #1f1f1f; font-weight: 400 }</style>"
    let out = RichText.uncolorHTML(dark)
    check("text colors gone", !out.contains("rgb(204, 204, 204)") && !out.contains("rgb(208, 208, 208)"))
    check("background colors gone", !out.contains("rgb(31, 31, 31)") && !out.contains("rgb(60, 60, 60)"))
    check("legacy bgcolor / font color gone", !out.contains("bgcolor") && !out.contains("color=\"white\""))
    check("<style> block colors gone", !out.contains("#ccc") && !out.contains("#1f1f1f"))
    check("border color, width and style kept", out.contains("border-color: rgb(69, 69, 69)") && out.contains("border-width: 1px"))
    check("font size, padding, weight kept", out.contains("font-size: 13px") && out.contains("padding: 2px 4px") && out.contains("font-weight: 400"))
    check("body text that says \"color: blue\" kept", out.contains("<b>color: blue</b>"))
    check("tags and text intact", out.contains("<table") && out.contains("Visited") && out.contains("<code"))
    MainActor.assumeIsolated {
        let payload = RichText.uncoloredPayload(html: dark, rtf: nil) ?? []
        check("payload has HTML and RTF", payload.map(\.0) == [.html, .rtf])
        if let rtf = payload.first(where: { $0.0 == .rtf })?.1, let a = NSAttributedString(rtf: rtf, documentAttributes: nil) {
            var colored = false
            a.enumerateAttributes(in: NSRange(location: 0, length: a.length)) { attrs, _, _ in
                if let c = attrs[.backgroundColor] as? NSColor, c.alphaComponent > 0 { colored = true }
                if let ps = attrs[.paragraphStyle] as? NSParagraphStyle, ps.textBlocks.contains(where: { $0.backgroundColor != nil }) { colored = true }
            }
            check("RTF has no background shading", !colored)
            check("RTF keeps the text", a.string.contains("Visited") && a.string.contains("x.pdf"))
        } else { check("RTF parses", false) }
        check("no formatting → nil (plain text paste)", RichText.uncoloredPayload(html: nil, rtf: nil) == nil)
    }
    print(fails == 0 ? "ALL PASS" : "\(fails) FAILED")
    exit(fails == 0 ? 0 : 1)

case "shelf-preview":
    // Offscreen render of the shelf: dark by default, "light" for the light
    // theme, "empty" for the empty state, "dropping" for the drop highlight.
    let out = args.count >= 2 ? args[1] : "shelf-preview.png"
    MainActor.assumeIsolated {
        _ = NSApplication.shared           // NSWorkspace.icon(forFile:) wants one
        let v = ShelfView(dark: !args.contains("light"))
        v.frame = NSRect(x: 0, y: 0, width: ShelfPad.width, height: ShelfPad.height)
        var items: [ShelfItem] = []
        if !args.contains("empty") {
            let img = NSImage(size: NSSize(width: 1200, height: 800))
            img.lockFocus()
            NSColor(srgbRed: 0.2, green: 0.5, blue: 0.9, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: 1200, height: 800).fill()
            img.unlockFocus()
            let png = img.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0) }?
                .representation(using: .png, properties: [:]) ?? Data()
            items = [
                ShelfItem(kind: .file(URL(fileURLWithPath: "/System/Applications/Notes.app"))),
                ShelfItem(kind: .image(png)),
                ShelfItem(kind: .text("Meter exchange notes — premise 4471, needs a return visit Thursday")),
                ShelfItem(kind: .file(URL(fileURLWithPath: "/etc/hosts"))),
                ShelfItem(kind: .text("https://powertools.geeksare.cool")),
            ]
        }
        v.moveMode = args.contains("move")
        v.previewItems(items, dropping: args.contains("dropping"))
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { exit(1) }
        v.cacheDisplay(in: v.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: out))
            print("wrote \(out) — shelf \(Int(v.bounds.width))x\(Int(v.bounds.height))")
        }
    }

case "shelf-dragout-test":
    // The other half of the drag. An AppKit drag session runs a modal loop
    // driven by the real mouse and cannot be simulated, but what it CARRIES is
    // just a pasteboard writer per row — so build each kind's writer, write it,
    // and read it back. Catches "wrote the wrong type" without a session.
    MainActor.assumeIsolated {
        var fails = 0
        func check(_ name: String, _ ok: Bool) {
            print("\(ok ? "PASS" : "FAIL") — \(name)")
            if !ok { fails += 1 }
        }
        let pb = NSPasteboard(name: NSPasteboard.Name("com.grc.whisper.shelf.dragout"))
        let url = URL(fileURLWithPath: "/etc/hosts")

        pb.clearContents()
        pb.writeObjects([url as NSURL])
        let back = (pb.readObjects(forClasses: [NSURL.self],
                                   options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        check("a file row carries a real file URL (\(back.first?.path ?? "none"))",
              back.first?.standardizedFileURL == url.standardizedFileURL)
        // This is what lets a file row land in Finder at all.
        check("…as public.file-url", pb.types?.contains(.fileURL) == true)

        pb.clearContents()
        let textItem = NSPasteboardItem()
        textItem.setString("shelved", forType: .string)
        pb.writeObjects([textItem])
        check("a text row carries .string", pb.string(forType: .string) == "shelved")

        let img = NSImage(size: NSSize(width: 4, height: 4))
        img.lockFocus(); NSColor.red.setFill(); NSRect(x: 0, y: 0, width: 4, height: 4).fill(); img.unlockFocus()
        let png = img.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0) }?
            .representation(using: .png, properties: [:]) ?? Data()
        pb.clearContents()
        let imgItem = NSPasteboardItem()
        imgItem.setData(png, forType: .png)
        pb.writeObjects([imgItem])
        check("an image row carries byte-identical PNG", pb.data(forType: .png) == png)

        print(fails == 0 ? "ALL PASS" : "\(fails) FAILED")
        exit(fails == 0 ? 0 : 1)
    }

case "shelf-drop-test":
    // The whole drop path, with no drag session and no window: because
    // performDragOperation is a one-liner over ShelfStore.ingest, a real
    // private pasteboard exercises exactly what a Finder drag would deliver.
    MainActor.assumeIsolated {
        var fails = 0
        func check(_ name: String, _ ok: Bool) {
            print("\(ok ? "PASS" : "FAIL") — \(name)")
            if !ok { fails += 1 }
        }
        let pb = NSPasteboard(name: NSPasteboard.Name("com.grc.whisper.shelf.test"))
        let store = ShelfStore(cap: 4)
        let tmp = FileManager.default.temporaryDirectory
        let urls = (1...3).map { tmp.appendingPathComponent("shelf-test-\($0).txt") }
        for (i, u) in urls.enumerated() { try? "file \(i)".write(to: u, atomically: true, encoding: .utf8) }
        defer { for u in urls { try? FileManager.default.removeItem(at: u) } }

        // THE bug this test exists for: string(forType:)/data(forType:) read
        // only the first pasteboard item, so a three-file drag lands one.
        pb.clearContents()
        pb.writeObjects(urls.map { $0 as NSURL })
        check("three files from one drag land three rows — got \(store.ingest(pb))", store.items.count == 3)

        pb.clearContents(); pb.setString("shelved text", forType: .string)
        _ = store.ingest(pb)
        check("text lands", store.items.first.map { if case .text = $0.kind { return true } else { return false } } ?? false)

        // An image arriving as TIFF must be stored as PNG, so re-dragging it is
        // format-stable.
        let img = NSImage(size: NSSize(width: 8, height: 8))
        img.lockFocus(); NSColor.systemTeal.setFill(); NSRect(x: 0, y: 0, width: 8, height: 8).fill(); img.unlockFocus()
        pb.clearContents()
        if let tiff = img.tiffRepresentation { pb.setData(tiff, forType: .tiff) }
        _ = store.ingest(pb)
        var isPNG = false
        if case .image(let data)? = store.items.first?.kind {
            isPNG = data.starts(with: [0x89, 0x50, 0x4E, 0x47])
        }
        check("a TIFF drop is normalised to PNG", isPNG)

        // The cap has a sane floor — asking for 4 gets 5, not 4.
        check("cap is clamped to its floor (\(store.cap))", store.cap == 5)
        check("five things on the shelf — got \(store.items.count)", store.items.count == 5)

        // Re-dropping the same file is not a second copy; it comes back to top.
        let before = store.items.count
        pb.clearContents(); pb.writeObjects([urls[0] as NSURL])
        let addedAgain = store.ingest(pb)
        check("re-dropping an existing file adds nothing — got \(addedAgain)", addedAgain == 0)
        check("…and moves it to the top", store.items.first?.fileURL?.lastPathComponent == urls[0].lastPathComponent)
        check("…leaving the count alone", store.items.count == before)

        // One past the cap: the oldest falls off rather than the shelf growing.
        let oldest = store.items.last?.dedupeKey
        pb.clearContents(); pb.setString("one too many", forType: .string)
        _ = store.ingest(pb)
        check("one past the cap still holds \(store.cap) — got \(store.items.count)",
              store.items.count == store.cap)
        check("…and it is the OLDEST that went", !store.items.contains { $0.dedupeKey == oldest })

        store.clear()
        check("clear empties it", store.items.isEmpty)

        // Oversize text is refused with a reason rather than silently dropped.
        var rejected: String?
        store.onReject = { rejected = $0 }
        pb.clearContents()
        pb.setString(String(repeating: "x", count: ShelfStore.maxChars + 1), forType: .string)
        _ = store.ingest(pb)
        check("oversize text is refused, with a reason (\(rejected ?? "none"))",
              store.items.isEmpty && rejected != nil)

        print(fails == 0 ? "ALL PASS" : "\(fails) FAILED")
        exit(fails == 0 ? 0 : 1)
    }

case "camera-test":
    // The feed cannot be proved by a screenshot — the picture is a CALayer fed
    // by the capture graph, and a region grab would need its own permission and
    // the user's screen. So prove the two things that matter without either:
    // (1) the hardware really delivers frames to THIS app, and (2) the session
    // is tied to the view's window lifetime, which is what makes the green LED
    // track the module being open. The camera does light for about a second.
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        var fails = 0
        func check(_ name: String, _ ok: Bool) {
            print("\(ok ? "PASS" : "FAIL") — \(name)")
            if !ok { fails += 1 }
        }
        let devices = CameraSurfaceView.devices()
        print("cameras: \(devices.map(\.localizedName).joined(separator: ", "))")
        check("at least one camera is discoverable", !devices.isEmpty)
        check("camera access is authorized (status \(CameraSurfaceView.authorization.rawValue))",
              CameraSurfaceView.authorization == .authorized)

        // (1) frames, via a data output — no window, no preview layer.
        final class Probe: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
            var size: CGSize?
            func captureOutput(_ o: AVCaptureOutput, didOutput sb: CMSampleBuffer,
                               from c: AVCaptureConnection) {
                guard size == nil, let fmt = CMSampleBufferGetFormatDescription(sb) else { return }
                let d = CMVideoFormatDescriptionGetDimensions(fmt)
                size = CGSize(width: Int(d.width), height: Int(d.height))
            }
        }
        if let device = devices.first, let input = try? AVCaptureDeviceInput(device: device) {
            let session = AVCaptureSession()
            let out = AVCaptureVideoDataOutput()
            let probe = Probe()
            out.setSampleBufferDelegate(probe, queue: DispatchQueue(label: "camera-test"))
            session.beginConfiguration()
            session.sessionPreset = .medium
            if session.canAddInput(input) { session.addInput(input) }
            if session.canAddOutput(out) { session.addOutput(out) }
            session.commitConfiguration()
            session.startRunning()
            let deadline = Date().addingTimeInterval(6)
            while probe.size == nil, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
            session.stopRunning()
            let got = probe.size
            check("the camera delivered a real frame \(got.map { "(\(Int($0.width))×\(Int($0.height)))" } ?? "— none")",
                  got != nil)
        } else {
            check("could build an input from the first camera", false)
        }

        // (2) lifetime: the session follows the view's window, which is what
        // ties the LED to the module being open. The window is parked far
        // offscreen so nothing flashes in front of the user.
        let win = NSWindow(contentRect: NSRect(x: -12000, y: -12000, width: 660, height: 274),
                           styleMask: [.borderless], backing: .buffered, defer: false)
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 660, height: 274))
        win.contentView = host
        let mod = CameraModuleView(deviceID: "", mirrored: true, remember: { _, _ in })
        mod.frame = host.bounds
        check("not capturing before it is on screen", !mod.isCapturing)
        host.addSubview(mod)
        win.orderBack(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))
        check("capturing once the module is in a window", mod.isCapturing)
        mod.removeFromSuperview()
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        check("stops the moment the module leaves the window (LED goes out)", !mod.isCapturing)
        win.orderOut(nil)

        print(fails == 0 ? "ALL PASS" : "\(fails) FAILED")
        exit(fails == 0 ? 0 : 1)
    }

case "notchhotkeys-preview":
    // Offscreen render of the notch's Hotkeys module, at the size it is hosted.
    let out = args.count >= 2 ? args[1] : "notchhotkeys-preview.png"
    MainActor.assumeIsolated {
        let host = NotchPreviewPlate(frame: NSRect(x: 0, y: 0, width: 660, height: 300))
        let v = HotkeysModuleView(hotkeyName: "Option + Shift", connections: [(key: "N", name: "Todo")])
        v.frame = host.bounds
        host.addSubview(v)
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { exit(1) }
        host.cacheDisplay(in: host.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: out))
            print("wrote \(out) — hotkeys 660x300")
        }
    }

case "notchtimers-preview":
    // "running" plants a countdown so the bar and the controls render.
    let out = args.count >= 2 ? args[1] : "notchtimers-preview.png"
    MainActor.assumeIsolated {
        if args.contains("running") { TimerCenter.shared.start(minutes: 25) }
        let host = NotchPreviewPlate(frame: NSRect(x: 0, y: 0, width: 660, height: 190))
        let v = TimersModuleView(frame: host.bounds)
        host.addSubview(v)
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { exit(1) }
        host.cacheDisplay(in: host.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: out))
            print("wrote \(out) — timers 660x190")
        }
        TimerCenter.shared.reset()
    }

case "notchcamera-preview":
    // Renders the module's CHROME and its failure states — not the feed, which
    // exists only on glass. Pass live|denied|nodevice|asking.
    let out = args.count >= 2 ? args[1] : "notchcamera-preview.png"
    MainActor.assumeIsolated {
        let state: CameraModuleView.State = args.contains("denied") ? .denied
            : args.contains("nodevice") ? .noDevice
            : args.contains("asking") ? .asking : .live
        let host = NotchPreviewPlate(frame: NSRect(x: 0, y: 0, width: 660, height: 274))
        let v = CameraModuleView(deviceID: "", mirrored: true, remember: { _, _ in })
        v.frame = host.bounds
        host.addSubview(v)
        v.previewState(state, deviceName: "MacBook Pro Camera", deviceCount: 2)
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { exit(1) }
        host.cacheDisplay(in: host.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: out))
            print("wrote \(out) — camera 660x274")
        }
    }

case "notchsystem-preview":
    // Offscreen render of the System module. Seeded by default so the PNG is
    // deterministic; "live" samples the real machine instead — which needs two
    // CPU readings, since busy % is a delta, so the run loop is pumped between
    // pulls rather than drawing the warming dash.
    let out = args.count >= 2 ? args[1] : "notchsystem-preview.png"
    MainActor.assumeIsolated {
        if args.contains("live") {
            _ = SystemStatsReader.shared.snapshot
            RunLoop.main.run(until: Date().addingTimeInterval(2.5))
            _ = SystemStatsReader.shared.snapshot
            RunLoop.main.run(until: Date().addingTimeInterval(1.0))
        } else {
            var s = SystemStatsReader.Snapshot()
            s.chip = "Apple M4 Pro"
            s.pCores = 8; s.eCores = 4; s.logicalCores = 12; s.gpuCores = 16
            s.memTotal = 51_539_607_552
            s.cpuBusy = 34.2; s.cpuP = 44.3; s.cpuE = 8.7
            s.gpuBusy = 22
            s.memUsed = 36_670_000_000; s.memWired = 2_960_000_000; s.memCompressed = 10_970_000_000
            s.pressure = 1; s.swapUsed = 0; s.swapTotal = 0
            s.netDownBps = 12_400_000; s.netUpBps = 410_000
            s.localIP = "192.168.1.24"; s.netInterface = "en0"
            s.load1 = 2.41; s.processes = 943; s.uptime = 127.5 * 3600
            s.batteryPercent = 33; s.charging = false; s.onAC = false; s.minutesRemaining = 114
            s.healthPercent = 89.9; s.cycles = 386; s.designCycles = 1000
            s.batteryTempC = 30.0; s.watts = 7.92
            s.warming = false
            SystemStatsReader.shared.seed(s)
        }
        let host = NotchPreviewPlate(frame: NSRect(x: 0, y: 0, width: 660, height: 274))
        let v = SystemModuleView(frame: host.bounds)
        host.addSubview(v)
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { exit(1) }
        host.cacheDisplay(in: host.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: out))
            print("wrote \(out) — system 660x274")
        }
    }

case "notchdisk-preview":
    // Offscreen render of the Disk module with PLANTED volumes, so the PNG is
    // deterministic and diffable: an internal SSD mid-transfer, a roomy
    // external, and a nearly-full stick to exercise the red tint and the ⏏.
    let out = args.count >= 2 ? args[1] : "notchdisk-preview.png"
    MainActor.assumeIsolated {
        var snap = DiskReader.Snapshot()
        snap.devices = [DiskReader.Device(bsd: "disk0", name: "APPLE SSD AP1024Z", isInternal: true,
                                          readBps: 412_000_000, writeBps: 18_000_000,
                                          totalRead: 5_435_733_581_824, totalWritten: 388_248_322_048)]
        snap.volumes = [
            DiskReader.Volume(name: "Macintosh HD", format: "APFS",
                              total: 994_662_584_320, used: 743_900_000_000, free: 250_762_584_320,
                              ejectable: false, isInternal: true,
                              url: URL(fileURLWithPath: "/"), device: "disk0"),
            DiskReader.Volume(name: "Field Archive", format: "ExFAT",
                              total: 2_000_000_000_000, used: 820_000_000_000, free: 1_180_000_000_000,
                              ejectable: true, isInternal: false,
                              url: URL(fileURLWithPath: "/Volumes/Field Archive"), device: "disk4"),
            DiskReader.Volume(name: "KYAW Transfer", format: "MS-DOS (FAT32)",
                              total: 32_000_000_000, used: 30_700_000_000, free: 1_300_000_000,
                              ejectable: true, isInternal: false,
                              url: URL(fileURLWithPath: "/Volumes/KYAW Transfer"), device: "disk5"),
        ]
        snap.warming = false
        // "live" renders the same view against the REAL disks instead — the
        // reader needs two counter samples before throughput exists, so pump
        // the run loop between pulls rather than drawing a warming dash.
        if args.contains("live") {
            _ = DiskReader.shared.snapshot
            RunLoop.main.run(until: Date().addingTimeInterval(2.5))
            _ = DiskReader.shared.snapshot
            RunLoop.main.run(until: Date().addingTimeInterval(1.0))
        } else {
            DiskReader.shared.seed(snap)
        }
        let host = NotchPreviewPlate(frame: NSRect(x: 0, y: 0, width: 660, height: 214))
        let v = DiskModuleView(frame: host.bounds)
        host.addSubview(v)
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { exit(1) }
        host.cacheDisplay(in: host.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: out))
            print("wrote \(out) — disk 660x214")
        }
    }

case "notchweather-preview":
    // Offscreen render of the MacNotch-style weather module with a planted
    // reading (no network), on the housing black, at the notch's body width.
    // "celsius" flips the unit.
    let out = args.count >= 2 ? args[1] : "notchweather-preview.png"
    MainActor.assumeIsolated {
        let places = [Config.WeatherPlace(name: "Denver, Colorado, US", lat: 39.739, lon: -104.985),
                      Config.WeatherPlace(name: "New York, US", lat: 40.713, lon: -74.006),
                      Config.WeatherPlace(name: "Phoenix, Arizona, US", lat: 33.448, lon: -112.074),
                      Config.WeatherPlace(name: "Vancouver, BC, CA", lat: 49.283, lon: -123.121)]
        let cal = Calendar.current
        let hourStart = cal.dateInterval(of: .hour, for: Date())?.start ?? Date()
        func reading(_ tempC: Double, _ code: Int, day: Bool) -> WeatherReader.Now {
            var n = WeatherReader.Now()
            n.tempC = tempC; n.feelsC = tempC - 1; n.windKph = 5; n.code = code; n.isDay = day
            n.highC = tempC + 6; n.lowC = tempC - 8; n.humidity = 59; n.uv = day ? 4 : 0
            n.rainChance = code >= 51 ? 40 : 0; n.pressureHPa = 1012
            n.sunrise = cal.date(bySettingHour: 6, minute: 6, second: 0, of: Date())
            n.sunset = cal.date(bySettingHour: 20, minute: 58, second: 0, of: Date())
            let curve: [Double] = [0, -1, -2, -2, -3, -3, -3, -2, 1, 3, 5, 7, 9]
            n.hours = curve.enumerated().map { i, d in
                WeatherReader.Hour(date: hourStart.addingTimeInterval(Double(i) * 3600), tempC: tempC + d,
                                   code: i == 12 ? 2 : code, isDay: day || i >= 6)
            }
            n.fetched = Date()
            return n
        }
        WeatherReader.shared.seed(lat: places[0].lat, lon: places[0].lon, reading(17, 0, day: false))
        WeatherReader.shared.seed(lat: places[1].lat, lon: places[1].lon, reading(24, 61, day: true))
        WeatherReader.shared.seed(lat: places[2].lat, lon: places[2].lon, reading(38, 0, day: true))
        WeatherReader.shared.seed(lat: places[3].lat, lon: places[3].lon, reading(15, 3, day: true))
        let host = NotchPreviewPlate(frame: NSRect(x: 0, y: 0, width: 660, height: 270))
        let v = WeatherModuleView(places: places, fahrenheit: !args.contains("celsius"))
        v.frame = host.bounds
        host.addSubview(v)
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { exit(1) }
        host.cacheDisplay(in: host.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: out))
            print("wrote \(out) — weather \(Int(host.frame.width))x\(Int(host.frame.height))")
        }
    }

case "notchstrip-preview":
    // Offscreen render of the strip against a synthetic housing, as
    // dockoverlay-preview does. Shapes: "list" (the agent list), "card"
    // (legacy single card); default is the collapsed strip. "rich" builds
    // MacNotch-style rows (icon column, chips, branch, elapsed, spend, a
    // waiting permission, two Recent rows); "wide=N" sets the list width
    // factor (default 3); "hover=N" lights row N's controls; "guides" strokes
    // the cutout (red), the band rects (yellow) and the content rects (green)
    // so the eye can check what the harness asserts. "title=…" sets the band
    // header; "rich" also draws the platform filter chips ("off=a,b" unticks).
    let out = args.count >= 2 ? args[1] : "notchstrip-preview.png"
    let shape = args.contains("list") ? "list"
        : (args.contains("card") ? "card" : (args.contains("picker") ? "picker"
        : (args.contains("tabs") ? "tabs" : "min")))
    let rich = args.contains("rich")
    let guides = args.contains("guides")
    let hoverRow = args.first(where: { $0.hasPrefix("hover=") }).flatMap { Int($0.dropFirst(6)) }
    let wide = args.first(where: { $0.hasPrefix("wide=") }).flatMap { Double($0.dropFirst(5)) }
    let titleArg = args.first(where: { $0.hasPrefix("title=") }).map { String($0.dropFirst(6)) }
    MainActor.assumeIsolated {
        if let wide { NotchStrip.listWidthFactor = CGFloat(wide) }
        let field = PadDock.Field(visible: NSRect(x: 0, y: 0, width: 1800, height: 1130),
                                  notch: NSRect(x: 790, y: 1131, width: 220, height: 38))
        let states: [(String, String, NSColor)] = [
            ("grc-power-tools", "needs permission", NSColor(srgbRed: 0.85, green: 0.47, blue: 0.34, alpha: 1)),
            ("gridops-ft-kyaw", "working…", NSColor(srgbRed: 0.25, green: 0.55, blue: 0.95, alpha: 1)),
            ("libre-crm-cci", "idle", NSColor(srgbRed: 0.35, green: 0.75, blue: 0.45, alpha: 1)),
            ("gridops-ft-njaw", "done — unseen", NSColor(srgbRed: 0.85, green: 0.47, blue: 0.34, alpha: 1)),
            ("grc-todo", "failed", NSColor(srgbRed: 0.95, green: 0.3, blue: 0.3, alpha: 1)),
        ]
        let marks = states.map { NotchStrip.Mark(color: $0.2, ring: $0.1 != "idle" && $0.1 != "working…") }
        var cards = states.map { NotchStrip.Card(title: $0.0, subtitle: $0.1, accent: $0.2) }
        var header: (title: String, active: Int)? = nil
        if rich {
            let blue = NSColor(srgbRed: 0.25, green: 0.55, blue: 0.95, alpha: 1)
            let terra = NSColor(srgbRed: 0.85, green: 0.47, blue: 0.34, alpha: 1)
            let grey = NSColor(white: 0.55, alpha: 1)
            func icon(_ bundle: String) -> NSImage? {
                NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle)
                    .map { NSWorkspace.shared.icon(forFile: $0.path) }
            }
            func row(_ repo: String, _ state: String, _ model: String, _ kind: String, _ branch: String,
                     _ task: String, _ activity: String, _ elapsed: String, _ metrics: String,
                     accent: NSColor, bundle: String, recent: Bool = false) -> NotchStrip.Card {
                var c = NotchStrip.Card(title: task, subtitle: activity, accent: accent, repo: repo,
                                        state: state, model: model, branch: branch, metrics: metrics)
                c.icon = icon(bundle); c.kind = kind; c.elapsed = elapsed; c.isRecent = recent
                if !recent { c.actions = [("✱", nil, {}), ("✎", nil, {}), ("⇆", nil, {}), ("■", nil, {})] }
                return c
            }
            cards = [
                row("aurora-shop", "Running", "Opus", "CLI", "feature/guest-checkout",
                    "Add cart persistence and guest checkout flow", "Editing CheckoutViewModel.swift",
                    "2m 4s", "28 msgs · 50.4k tok", accent: blue, bundle: "com.apple.Terminal"),
                row("northwind-api", "Permission", "Sonnet", "IDE", "docs/inventory-webhooks",
                    "Sketch OpenAPI for inventory webhooks", "Bash: npm run generate:openapi",
                    "18m", "12 msgs · 21.3k tok", accent: terra, bundle: "com.google.antigravity-ide"),
                row("orbit-ios", "Running", "GPT", "Codex", "fix/map-clustering",
                    "Fix map clustering on zoom", "Editing MapClusterController.swift",
                    "8m", "16 msgs · 9.8k tok", accent: blue, bundle: "com.openai.codex"),
                row("ledger-web", "", "GPT", "Codex", "feature/invoice-pdf",
                    "Invoice PDF export polish", "", "1h 35m ago", "9 msgs · 12.1k tok",
                    accent: grey, bundle: "com.openai.codex", recent: true),
                row("grc-todo", "", "Haiku", "CLI", "main",
                    "Fix due-date timezone in the Today view", "", "3h 2m ago", "41 msgs · 88.0k tok",
                    accent: grey, bundle: "com.apple.Terminal", recent: true),
            ]
            // The waiting row keeps ✓/✕ on, as the real source does.
            cards[1].actionsAlways = true
            cards[1].actions = [("✓", NSColor(srgbRed: 0.35, green: 0.75, blue: 0.45, alpha: 1), {}),
                                ("✕", NSColor(srgbRed: 0.95, green: 0.3, blue: 0.3, alpha: 1), {})]
            header = (title: titleArg ?? "Agents", active: 3)
        }
        let v = NotchStripView()
        v.showGuides = guides
        // One list of tiles for every shape that draws the module row.
        let tiles: [(glyph: String, symbol: String?, title: String)] = [
            ("⌨", "keyboard", "Hotkeys"), ("▦", "rectangle.split.2x2", "Snap"),
            ("◷", "clock", "Clock"), ("▤", "calendar", "Calendar"), ("◵", "timer", "Timers"),
            ("☀", "sun.max", "Weather"),
            ("◫", "terminal", "Agent Pad"), ("⊞", "square.grid.2x2", "Macro Pad"),
            ("⊟", "tray.and.arrow.down", "Shelf"), ("✎", "waveform.and.mic", "Meetings"), ("✦", "sparkles", "Ask"),
            ("◔", "gauge.medium", "Usage"), ("❖", "cpu", "System"),
            ("☰", "internaldrive", "Disk"), ("◉", "camera", "Camera"),
            ("⚙", "gearshape", "Settings")]
        switch shape {
        case "list":
            v.listHeader = header
            if rich {
                let off = Set((args.first { $0.hasPrefix("off=") }?.dropFirst(4) ?? "")
                    .split(separator: ",").map(String.init))
                let counts = ["claude": 2, "vscode": 0, "antigravity": 1, "codex": 2, "cursor": 0, "grok": 0]
                v.filters = AppController.notchPlatforms.map {
                    NotchStrip.Filter(id: $0.id, title: $0.name, on: !off.contains($0.id), count: counts[$0.id] ?? 0)
                }
            }
            // The agent list carries the module row too, so the preview has to
            // pass it or it renders a shape the app no longer draws. Agent Pad
            // is the active tile — the list IS its content.
            v.configure(groups: [marks], cards: cards, listMode: true, field: field,
                        tabs: tiles.map { (glyph: $0.glyph, symbol: $0.symbol, title: $0.title,
                                           active: $0.title == "Agent Pad") })
        case "picker", "tabs":
            // The module row as the app registers it, pads and Settings included;
            // "tabs" draws the same set as the tab row over an open module (Weather).
            if shape == "tabs" {
                v.configure(groups: [marks], cards: [], listMode: false, field: field, moduleHeight: 60,
                            tabs: tiles.map { (glyph: $0.glyph, symbol: $0.symbol, title: $0.title,
                                               active: $0.title == "Weather") })
            } else {
                v.configure(groups: [marks], cards: [], listMode: false, field: field, picker: tiles)
            }
        case "card":
            var one = cards[0]
            one.actions = [("✓", NSColor(srgbRed: 0.35, green: 0.75, blue: 0.45, alpha: 1), {}),
                           ("✕", NSColor(srgbRed: 0.95, green: 0.3, blue: 0.3, alpha: 1), {})]
            v.configure(groups: [marks], cards: [one], listMode: false, field: field)
        default: v.configure(groups: [marks], cards: [], listMode: false, field: field)
        }
        v.frame = NSRect(origin: .zero, size: v.fittingSize)
        // After the frame: setFrameSize clears every hover state, so a preview hover
        // has to land once the size is final.
        if shape == "list" { v.previewState(hoverRow: hoverRow) }
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { exit(1) }
        v.cacheDisplay(in: v.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: out))
            print("wrote \(out) — \(shape) \(Int(v.frame.width))x\(Int(v.frame.height))")
        }
    }

case "notchstrip-live-test":
    // The notch strip, driven headlessly. The assertion that matters is the
    // CUTOUT one, and it is deliberately geometric rather than a screenshot:
    // `screencapture` reads the framebuffer, which faithfully contains the
    // pixels behind the camera housing that no human can ever see. A
    // screenshot-based check would pass on precisely the bug it exists to
    // catch — five marks were once drawn dead centre of the housing and looked
    // perfect in a capture.
    MainActor.assumeIsolated {
        // Shield BOTH state files: this test writes placement and config.
        let placementURL = Config.appSupportDir.appendingPathComponent("pad-placement.json")
        let placementBackup = try? Data(contentsOf: placementURL)
        func finish(_ code: Int32) -> Never {
            if let placementBackup { try? placementBackup.write(to: placementURL, options: .atomic) }
            else { try? FileManager.default.removeItem(at: placementURL) }
            exit(code)
        }
        var failures = 0
        func check(_ ok: Bool, _ label: String) {
            print("\(ok ? "PASS" : "FAIL") — \(label)")
            if !ok { failures += 1 }
        }
        func pump(_ s: Double = 0.2) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }

        guard let screen = NSScreen.screens.first(where: { PadDock.Field(screen: $0).hasNotch }) else {
            print("no notched display — the strip is only ever built on one, nothing to test")
            finish(0)
        }
        let field = PadDock.Field(screen: screen)
        print("housing \(Int(field.notch.minX))…\(Int(field.notch.maxX)) x \(Int(field.notch.minY))…\(Int(field.notch.maxY))")

        // Fake sources: counts are driven from here so the sweep can push the
        // layout well past its caps.
        var agentCount = 3
        var quotaOn = false
        var permissionWaiting = false
        var answered: [String] = []
        var clicked: [(String, Int)] = []
        let strip = NotchStrip()
        var recentCount = 0
        strip.register(NotchStrip.Source(
            id: "agents", priority: 0, maxMarks: 5,
            marks: { (0..<agentCount).map { i in
                NotchStrip.Mark(color: .systemBlue, ring: i == 0, tooltip: "s\(i)") } },
            // Mirrors the real source: no card past the last real session, so
            // the overflow dot's index cannot conjure one.
            card: { i in
                guard i < agentCount else { return nil }
                var c = NotchStrip.Card(title: "task \(i)", subtitle: "Bash: ls",
                                        accent: .systemOrange, repo: "repo\(i)",
                                        state: "Running", model: "Opus", branch: "main",
                                        metrics: "12 msgs · 3.4k tok")
                // Only row 0 is waiting, so the test can prove the buttons
                // appear on the right row and nowhere else.
                if permissionWaiting && i == 0 {
                    c.state = "Permission"
                    c.actionsAlways = true
                    c.actions = [("✓", .systemGreen, { answered.append("accept") }),
                                 ("✕", .systemRed, { answered.append("deny") })]
                } else {
                    c.actions = [("✱", nil, { answered.append("model") }),
                                 ("✎", nil, { answered.append("prompt") }),
                                 ("⇆", nil, { answered.append("mode") }),
                                 ("■", nil, { answered.append("interrupt") })]
                }
                return c
            },
            activate: { clicked.append(("agents", $0)) },
            header: { (title: "Agents", active: agentCount) },
            // Finished sessions for the Recent divider — none until a check asks.
            recent: {
                (0..<recentCount).map { i in
                    var c = NotchStrip.Card(title: "done \(i)", subtitle: "", accent: .systemGray,
                                            repo: "old\(i)", model: "Opus", branch: "main",
                                            metrics: "9 msgs · 1.2k tok")
                    c.elapsed = "1h ago"
                    // The real source gives finished rows one control: ✕ clears them.
                    c.actionsAlways = true
                    c.actions = [("✕", nil, { answered.append("dismiss-recent") })]
                    return c
                }
            }))
        strip.register(NotchStrip.Source(
            id: "quota", priority: 10, maxMarks: 1,
            marks: { quotaOn ? [NotchStrip.Mark(color: .systemOrange, tooltip: "82%")] : [] },
            card: { _ in NotchStrip.Card(title: "82% used", subtitle: "resets in 2h", accent: .systemOrange) },
            activate: { clicked.append(("quota", $0)) }))

        // 1: nothing to say and no modules ⇒ no pixels at all. (With modules the
        // launcher keeps the notch up — 15d.)
        agentCount = 0
        strip.apply(master: true, enabled: ["agents", "quota"])
        pump()
        check(!strip.isVisible, "1: zero marks, no modules ⇒ no window (no placeholder dot)")

        // 2: Min geometry.
        agentCount = 3
        strip.refresh(); pump(0.4)
        let minFrame = strip.frame
        check(strip.isVisible, "2a: marks ⇒ window")
        check(abs(minFrame.maxY - screen.frame.maxY) < 1, "2b: flush with the top of the screen")
        // Min is NOT centred: each shoulder is sized for its own cluster, so a
        // lopsided set of sources does not pay for empty plate on the quiet
        // side. What must hold is that the pill straddles the housing.
        check(minFrame.minX <= field.notch.minX + 1 && minFrame.maxX >= field.notch.maxX - 1,
              "2c: straddles the housing (\(Int(minFrame.minX))…\(Int(minFrame.maxX)))")
        check(minFrame.width < field.notch.width + 200,
              "2c2: no empty plate on a shoulder with nothing on it")
        check(minFrame.height <= field.notch.height + 1, "2d: Min fits inside the menu-bar band")

        // 3: THE cutout sweep — no drawn content may land behind the housing,
        // at any count, in any combination of sources, in either state.
        var worstOverlap = 0
        for on in [Set(["agents"]), Set(["quota"]), Set(["agents", "quota"])] {
            for n in 0...12 {
                agentCount = n
                quotaOn = on.contains("quota")
                strip.apply(master: true, enabled: on)
                // Outlast the 0.22s Min↔Mid morph: mid-animation `panel.frame`
                // is an in-flight value, so mapping view rects through it
                // reports positions the settled layout never occupies.
                pump(0.3)
                let bad = strip.contentRectsInScreen.filter { $0.intersects(field.notch) }
                worstOverlap += bad.count
                if !bad.isEmpty {
                    print("   overlap: sources=\(on.sorted()) agents=\(n) rects=\(bad.map { "\(Int($0.minX))…\(Int($0.maxX))" })")
                }
            }
        }
        check(worstOverlap == 0, "3: nothing drawn behind the housing across 39 layouts (Min)")

        // 4: the notch never opens ITSELF. A permission arriving must leave
        // the strip collapsed — the ✓/✕ live on the row, one hover away.
        agentCount = 3
        quotaOn = true
        permissionWaiting = true
        strip.apply(master: true, enabled: ["agents", "quota"]); pump(0.4)
        check(strip.mode == .min, "4a: a waiting permission does NOT open the notch")
        check(abs(strip.frame.height - field.notch.height) < 1,
              "4b: still Min height (\(Int(strip.frame.height))pt) with a permission pending")
        let ringed = strip.placedMarks.filter { $0.source == 0 }.count
        check(ringed > 0, "4c: it is still represented — \(ringed) agent mark(s) on the strip")

        // 5: hovering is the ONLY way in, and it collapses back.
        strip.openList(source: 0); pump(0.4)
        check(strip.frame.height > field.notch.height, "5a: hover expands")
        strip.collapse(); pump(0.4)
        check(abs(strip.frame.height - minFrame.height) < 1, "5b: collapse returns to Min height")

        // 6: a dot click PINS the list open — it must not fire activate, and it
        // must not close when the cursor leaves.
        if let (panel, view) = strip.testSurface, let target = strip.placedMarks.last {
            let p = view.convert(NSPoint(x: target.rect.midX, y: target.rect.midY), to: nil)
            let ev = NSEvent.mouseEvent(with: .leftMouseDown, location: p, modifierFlags: [],
                                        timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: panel.windowNumber, context: nil,
                                        eventNumber: 0, clickCount: 1, pressure: 1)!
            clicked.removeAll()
            view.mouseDown(with: ev)
            pump(0.4)
            check(clicked.isEmpty, "6a: a dot click does NOT activate (would have opened the pad)")
            check(strip.frame.height > field.notch.height, "6b: a dot click expands the notch")
            // Pinned: the cursor leaving must not take it away.
            view.mouseExited(with: ev)
            pump(0.4)
            check(strip.frame.height > field.notch.height, "6c: pinned — leaving does not collapse it")
            strip.collapse(); pump(0.3)
        } else {
            check(false, "6: no surface to click")
        }

        // 7: master off ⇒ gone.
        strip.apply(master: false, enabled: ["agents", "quota"]); pump(0.2)
        check(!strip.isVisible, "7: master switch off ⇒ no window")

        // 9: the HOVER shape — every session at once, not one at a time.
        agentCount = 8
        quotaOn = false
        strip.apply(master: true, enabled: ["agents"]); pump(0.3)
        strip.openList(source: 0); pump(0.4)
        let list = strip.frame
        let rows = strip.testSurface?.view.listRowRects ?? []
        // 8 sessions cap to 5 marks + an overflow dot; the overflow has no card,
        // so the list shows the 5 real ones.
        check(rows.count == NotchStrip.maxListRows,
              "9a: hover lists sessions up to the row cap (\(rows.count) rows for 8 sessions)")
        let listCap = field.notch.height + NotchStrip.listPad * 2 + NotchStrip.maxListContent
        check(list.height <= listCap + 1,
              "9b: list height \(Int(list.height)) within the \(Int(listCap))pt cap — still Mid, never Max")
        let widthCap = min(field.notch.width * NotchStrip.listWidthFactor, NotchStrip.maxListWidth)
            + 2 * NotchStrip.flareOut
        check(list.width <= widthCap + 1,
              "9c: list width \(Int(list.width)) within the list cap \(Int(widthCap)) (+ flare)")
        let listBad = strip.contentRectsInScreen.filter { $0.intersects(field.notch) }
        check(listBad.isEmpty, "9d: list rows clear of the housing")
        check(strip.contentRectsInScreen.allSatisfy { $0.maxY <= field.notch.minY + 1 },
              "9e: list rows entirely BELOW the housing")
        // 9f: the band header lives on the FLANKS. It sits outside contentRects
        // on purpose (the band is where it belongs), so it gets its own check.
        let band = strip.bandRectsInScreen
        check(band.count == 3, "9f: header, ↻ and launcher all present in the band (\(band.count))")
        check(band.allSatisfy { !$0.insetBy(dx: -8, dy: 0).intersects(field.notch) },
              "9f2: nothing in the band within 8pt of the housing")
        // 9g: finished rows ride after the live ones, under a divider — and the
        // whole thing still fits the cap.
        recentCount = 2
        strip.openList(source: 0); pump(0.4)
        let rows2 = strip.testSurface?.view.listRowRects ?? []
        check(rows2.count == NotchStrip.maxListRows + 2, "9g: 5 live + 2 recent rows (\(rows2.count))")
        check(strip.frame.height <= listCap + 1,
              "9g2: with Recent the list still fits the cap (\(Int(strip.frame.height)) ≤ \(Int(listCap)))")
        check(strip.contentRectsInScreen.allSatisfy { $0.maxY <= field.notch.minY + 1 },
              "9g3: Recent rows and divider entirely below the housing")
        check(rows2.count > 5 && rows2[5].minY - rows2[4].maxY >= NotchStrip.recentHeaderH - 1,
              "9g4: the Recent divider has its own slot between live and finished rows")
        // 9g5/9g6: each finished row carries its ✕, and clicking it fires the
        // dismiss in place — it neither focuses nor folds the notch on its own.
        let recentActs = strip.testSurface?.view.listActionRects.filter { $0.row >= NotchStrip.maxListRows } ?? []
        check(recentActs.count == 2, "9g5: each Recent row carries its ✕ (\(recentActs.count) found)")
        if let (panel, view) = strip.testSurface, let xr = recentActs.first {
            answered.removeAll(); clicked.removeAll()
            let ev = NSEvent.mouseEvent(with: .leftMouseDown,
                                        location: view.convert(NSPoint(x: xr.rect.midX, y: xr.rect.midY), to: nil),
                                        modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: panel.windowNumber, context: nil,
                                        eventNumber: 0, clickCount: 1, pressure: 1)!
            view.mouseDown(with: ev); pump(0.1)
            check(answered == ["dismiss-recent"] && clicked.isEmpty,
                  "9g6: ✕ on a Recent row dismisses in place — got \(answered), clicked \(clicked.count)")
        } else {
            check(false, "9g6: no ✕ to click")
        }
        answered.removeAll()   // 11c compares the whole list
        recentCount = 0
        strip.openList(source: 0); pump(0.3)

        // 10: a row click routes to that row's session, not the hovered dot's.
        clicked.removeAll()
        if let (panel, view) = strip.testSurface, rows.count > 2 {
            let r = rows[2]
            let p = view.convert(NSPoint(x: r.midX, y: r.midY), to: nil)
            let ev = NSEvent.mouseEvent(with: .leftMouseDown, location: p, modifierFlags: [],
                                        timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: panel.windowNumber, context: nil,
                                        eventNumber: 0, clickCount: 1, pressure: 1)!
            view.mouseDown(with: ev)
            pump(0.1)
            check(clicked.last?.0 == "agents" && clicked.last?.1 == 2,
                  "10a: row 3 acts on agents[2] (focus, not open-the-pad) — got \(clicked.last.map { "\($0.0)[\($0.1)]" } ?? "nothing")")
            check(strip.mode == .min, "10b: acting on a row collapses the notch")
        } else {
            check(false, "10: no rows to click")
        }
        strip.collapse(); pump(0.3)

        // 11: answering from the row — the whole point of moving ✓/✕ there.
        agentCount = 3
        permissionWaiting = true
        strip.apply(master: true, enabled: ["agents"]); pump(0.3)
        strip.openList(source: 0); pump(0.4)
        let acts = strip.testSurface?.view.listActionRects ?? []
        check(acts.filter { $0.row == 0 }.count == 2, "11a: the waiting row carries ✓ and ✕")
        check(acts.allSatisfy { $0.row == 0 },
              "11b: un-hovered rows keep their controls hidden (waiting row aside)")
        if let (panel, view) = strip.testSurface, let accept = acts.first(where: { $0.row == 0 && $0.index == 0 }) {
            let p = view.convert(NSPoint(x: accept.rect.midX, y: accept.rect.midY), to: nil)
            let ev = NSEvent.mouseEvent(with: .leftMouseDown, location: p, modifierFlags: [],
                                        timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: panel.windowNumber, context: nil,
                                        eventNumber: 0, clickCount: 1, pressure: 1)!
            clicked.removeAll()
            view.mouseDown(with: ev)
            pump(0.1)
            check(answered == ["accept"], "11c: ✓ answered in place — got \(answered)")
            check(clicked.isEmpty, "11d: answering did NOT also open the pad")
        } else {
            check(false, "11: no ✓ to click")
        }
        strip.collapse(); permissionWaiting = false; pump(0.3)

        // 12: the full control set — a hovered row carries the pad's four.
        agentCount = 3
        strip.apply(master: true, enabled: ["agents"]); pump(0.3)
        strip.openList(source: 0); pump(0.4)
        if let (panel, view) = strip.testSurface {
            let row = view.listRowRects[1]
            let move = NSEvent.mouseEvent(with: .mouseMoved,
                                          location: view.convert(NSPoint(x: row.midX, y: row.midY), to: nil),
                                          modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: panel.windowNumber, context: nil,
                                          eventNumber: 0, clickCount: 0, pressure: 0)!
            view.mouseMoved(with: move)
            view.display()
            let hovered = view.listActionRects.filter { $0.row == 1 }
            check(hovered.count == 4, "12a: a hovered row carries all four controls (\(hovered.count))")
            check(view.listActionRects.allSatisfy { $0.row == 1 },
                  "12b: only the hovered row shows them")
            answered.removeAll(); clicked.removeAll()
            if let interrupt = hovered.first(where: { $0.index == 3 }) {
                let ev = NSEvent.mouseEvent(with: .leftMouseDown,
                                            location: view.convert(NSPoint(x: interrupt.rect.midX, y: interrupt.rect.midY), to: nil),
                                            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: panel.windowNumber, context: nil,
                                            eventNumber: 0, clickCount: 1, pressure: 1)!
                view.mouseDown(with: ev)
                pump(0.1)
                check(answered == ["interrupt"], "12c: ■ interrupts that row — got \(answered)")
                check(clicked.isEmpty, "12d: a control does not also focus/open")
            } else {
                check(false, "12c: no ■ to click")
            }
        } else {
            check(false, "12: no surface")
        }
        strip.collapse(); pump(0.3)

        // 13: modules — the panels the notch HOSTS. Registered as fakes so the
        // shape is tested, not the content.
        agentCount = 3
        strip.apply(master: true, enabled: ["agents"]); pump(0.3)
        var opened: [String] = []
        for (id, h) in [("alpha", CGFloat(200)), ("beta", CGFloat(999))] {
            strip.registerModule(NotchStrip.Module(id: id, glyph: "◆", title: id, height: h) {
                let v = NSView(frame: .zero)
                v.wantsLayer = true
                opened.append(id)
                return v
            })
        }
        strip.refresh(); pump(0.4)
        // The ⋯ mark rides at the end as its own group.
        let withPicker = strip.placedMarks
        check(withPicker.contains { $0.source == 1 }, "13a: the ⋯ mark joins the strip")
        let pickerBad = strip.contentRectsInScreen.filter { $0.intersects(field.notch) }
        check(pickerBad.isEmpty, "13b: the ⋯ mark is clear of the housing")

        // 13b1-2: the grid mark opens the module row on HOVER, unpinned — leave
        // and it folds back; only a tile click (13e) keeps it.
        if let (panel, view) = strip.testSurface, let grid = withPicker.first(where: { $0.source == 1 }) {
            let move = NSEvent.mouseEvent(with: .mouseMoved,
                                          location: view.convert(NSPoint(x: grid.rect.midX, y: grid.rect.midY), to: nil),
                                          modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: panel.windowNumber, context: nil,
                                          eventNumber: 0, clickCount: 0, pressure: 0)!
            view.mouseMoved(with: move); pump(0.4)
            check(strip.mode == .picker, "13b1: hovering the grid mark opens the module row")
            check(strip.frame.height > field.notch.height, "13b2: …and the strip grew (h \(Int(strip.frame.height)))")
            // 13b3a: an exit whose location is still INSIDE the bounds is a
            // resize/tracking-rebuild artifact, not a leave — the row must
            // stand, or hover-open flaps open→closed forever.
            let insideExit = NSEvent.mouseEvent(with: .mouseMoved,
                                                location: view.convert(NSPoint(x: grid.rect.midX, y: grid.rect.midY), to: nil),
                                                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: panel.windowNumber, context: nil,
                                                eventNumber: 0, clickCount: 0, pressure: 0)!
            view.mouseExited(with: insideExit); pump(0.3)
            check(strip.mode == .picker, "13b3a: an exit still inside the bounds does NOT collapse (no flap)")
            // 13b3b: a genuine leave — location off the window — folds it back.
            let outsideExit = NSEvent.mouseEvent(with: .mouseMoved,
                                                 location: view.convert(NSPoint(x: -50, y: -50), to: nil),
                                                 modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: panel.windowNumber, context: nil,
                                                 eventNumber: 0, clickCount: 0, pressure: 0)!
            view.mouseExited(with: outsideExit); pump(0.4)
            check(strip.mode == .min, "13b3: leaving folds a hover-opened row back to Min")
            // 13b4: a CLICK on the grid mark from Min opens the row PINNED —
            // the one path the live driver takes and the harness never did.
            let down = NSEvent.mouseEvent(with: .leftMouseDown,
                                          location: view.convert(NSPoint(x: grid.rect.midX, y: grid.rect.midY), to: nil),
                                          modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: panel.windowNumber, context: nil,
                                          eventNumber: 0, clickCount: 1, pressure: 1)!
            view.mouseDown(with: down); pump(0.4)
            check(strip.mode == .picker, "13b4: clicking the grid mark opens the module row")
            view.mouseExited(with: move); pump(0.4)
            check(strip.mode == .picker, "13b5: …pinned — leaving does not fold a clicked row")
            strip.collapse(); pump(0.3)
        } else {
            check(false, "13b1: no grid mark to hover")
        }

        strip.openPicker(); pump(0.4)
        check(strip.frame.height > field.notch.height, "13c: ⋯ opens the module row")
        check(strip.contentRectsInScreen.allSatisfy { $0.maxY <= field.notch.minY + 1 },
              "13d: module row sits below the housing")

        // 13n: the launcher is ONE row of icons, laid out exactly like the tab
        // row — same height, same columns — so opening a module never moves or
        // resizes the tile you clicked from. Checked on a detached view so it
        // cannot disturb the strip's module count, which every later
        // index-based check depends on.
        do {
            let v = NotchStripView()
            v.configure(groups: [[]], cards: [], listMode: false, field: field,
                        picker: (0..<14).map { (glyph: "◆", symbol: nil, title: "Module \($0)") })
            v.frame = NSRect(origin: .zero, size: v.fittingSize)
            let first = v.tileRect(0), last = v.tileRect(13)
            check(abs(first.minY - last.minY) < 0.5,
                  "13n: all 14 tiles sit on ONE row (y \(Int(first.minY)) vs \(Int(last.minY)))")
            check(abs(first.height - NotchStrip.moduleTabRow) < 0.5,
                  "13n2: a launcher tile is the tab row's height (\(Int(first.height))pt)")
            check(abs(v.fittingSize.height - (field.notch.height + NotchStrip.pickerRow)) < 0.5,
                  "13n3: the panel is exactly housing + one row (\(Int(v.fittingSize.height))pt)")
            check(last.maxX <= v.fittingSize.width + 0.5,
                  "13n4: the last tile stays inside the body (\(Int(last.maxX)) of \(Int(v.fittingSize.width)))")
            // The launcher and the tab row must stay identical — they have
            // drifted apart twice now.
            let tabbed = NotchStripView()
            tabbed.configure(groups: [[]], cards: [], listMode: false, field: field, moduleHeight: 60,
                             tabs: (0..<14).map { (glyph: "◆", symbol: nil, title: "Module \($0)", active: $0 == 0) })
            tabbed.frame = NSRect(origin: .zero, size: tabbed.fittingSize)
            check(abs(tabbed.tabRect(0).width - first.width) < 0.5
                  && abs(tabbed.tabRect(0).height - first.height) < 0.5,
                  "13n5: launcher tile and tab are the same rect (\(Int(first.width))×\(Int(first.height)))")
        }

        // 13p: the agent list KEEPS the module row. Without it, opening the
        // list was a dead end — every other module vanished and the only way
        // back was the 18pt mark up in the band. Checked HERE, not back at 12,
        // because no modules are registered yet at that point and an empty row
        // is the right answer then.
        strip.openList(source: 0); pump(0.4)
        if let (_, view) = strip.testSurface {
            check(abs(view.tabsOffset - NotchStrip.moduleTabRow) < 0.5,
                  "13p: the agent list carries the module row (\(Int(view.tabsOffset))pt)")
            check((view.listRowRects.first?.minY ?? 0) >= NotchStrip.moduleTabRow,
                  "13p2: …and its session rows start below that row")
            check(view.tabRect(0).maxY <= (view.listRowRects.first?.minY ?? 0) + 0.5,
                  "13p3: …with no overlap between a tab and the first row")
            check(abs(view.tabRect(0).height - NotchStrip.moduleTabRow) < 0.5,
                  "13p4: …at the same height it has over a module")
        }
        strip.collapse(); pump(0.3)
        // 13p5: opened from its DOTS the list drops the row — the cursor comes
        // down from the menu bar and would otherwise brush tiles on the way.
        strip.openList(source: 0, fromDot: true); pump(0.4)
        if let (_, view) = strip.testSurface {
            check(view.tabsOffset == 0 && !view.listRowRects.isEmpty
                  && !view.contentRects.contains { $0.minY < NotchStrip.moduleTabRow + 38 && $0.height == NotchStrip.moduleTabRow },
                  "13p5: a dot-opened list has no module row (\(Int(view.tabsOffset))pt)")
        }
        strip.collapse(); pump(0.3)

        // 13q: files aimed at the housing. The drag itself is a modal AppKit
        // loop driven by the real mouse and cannot be simulated, but the two
        // things that make it possible can: the view accepts the types, and a
        // drag entering opens a panel big enough to aim at instead of leaving
        // a 38pt sliver of camera housing.
        do {
            let v = NotchStripView()
            v.registerDropTypes()
            check(v.registeredDraggedTypes.contains(.fileURL),
                  "13q: the notch accepts dragged files")
            check(v.registeredDraggedTypes.contains(.string) && v.registeredDraggedTypes.contains(.png),
                  "13q2: …and dragged text and images")
            v.configure(groups: [[]], cards: [], listMode: false, field: field, dropPrompt: true)
            check(abs(v.fittingSize.height - (field.notch.height + NotchStrip.dropRow)) < 0.5,
                  "13q3: a drag opens a \(Int(NotchStrip.dropRow))pt target (\(Int(v.fittingSize.height))pt total)")
            check(v.isMid, "13q4: …drawn as an expanded panel, not the Min pill")
        }

        strip.openModule(0); pump(0.4)
        check(opened.contains("alpha"), "13e: opening a module builds its view")
        check(abs(strip.frame.height - (field.notch.height + NotchStrip.moduleTabRow + 200)) < 1,
              "13f: hosted at its own height plus the tab row (\(Int(strip.frame.height))pt)")
        check(strip.contentRectsInScreen.allSatisfy { $0.maxY <= field.notch.minY + 1 },
              "13g: hosted content sits below the housing")

        // A module asking for more than the ceiling gets the ceiling.
        strip.openModule(1); pump(0.4)
        let capped = field.notch.height + NotchStrip.maxModuleContent
        check(abs(strip.frame.height - capped) < 1,
              "13h: a 999pt module is clamped to \(Int(capped))pt — the notch stays a notch")
        // 13j-l: the tab row is the way BETWEEN modules and the way OUT. Without
        // it a module was a dead end — mouseDown returned before the click
        // handler, so nothing could close or switch it.
        strip.openModule(0); pump(0.4)
        if let (panel, view) = strip.testSurface {
            func clickTab(_ i: Int) {
                let r = view.tabRect(i)
                let ev = NSEvent.mouseEvent(with: .leftMouseDown,
                                            location: view.convert(NSPoint(x: r.midX, y: r.midY), to: nil),
                                            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: panel.windowNumber, context: nil,
                                            eventNumber: 0, clickCount: 1, pressure: 1)!
                view.mouseDown(with: ev)
            }
            opened.removeAll()
            clickTab(1); pump(0.4)
            check(opened.contains("beta"), "13j: a tab switches module without leaving the notch")
            // 13j2-3: the tab row IS the module row — same height, same tile
            // width — so icons never shrink when a module opens; the ✕ rides
            // in the band beside the camera, clear of the housing.
            let tab0 = view.tabRect(0)
            check(abs(tab0.height - NotchStrip.moduleTabRow) < 0.5
                  && abs(tab0.width - view.contentW / CGFloat(strip.moduleCount)) < 0.5,
                  "13j2: tabs keep the launcher's columns in the icon-only row "
                  + "(\(Int(tab0.width))×\(Int(tab0.height)))")
            let closeBand = strip.bandRectsInScreen
            check(closeBand.count == 1 && closeBand.allSatisfy {
                      $0.minY >= field.notch.minY - 1 && !$0.insetBy(dx: -8, dy: 0).intersects(field.notch) },
                  "13j3: the ✕ sits in the band beside the camera, clear of the housing")
            clickTab(-1); pump(0.4)
            check(abs(strip.frame.height - minFrame.height) < 1, "13k: ✕ on the tab row closes")
        } else {
            check(false, "13j: no surface")
        }
        strip.collapse(); pump(0.4)
        check(abs(strip.frame.height - minFrame.height) < 1, "13l: collapse returns to Min")

        // 13m: an ACTION module (Settings) fires its `open` and folds the notch
        // away instead of hosting a panel — the shape Settings needs, since its
        // window cannot live under the housing.
        var settingsOpened = 0
        strip.registerModule(NotchStrip.Module(id: "settings", glyph: "⚙", title: "Settings",
                                               height: 0, make: { NSView() },
                                               open: { settingsOpened += 1 }))
        strip.openPicker(); pump(0.3)
        let settingsIdx = strip.moduleCount - 1
        strip.openModule(settingsIdx); pump(0.4)
        check(settingsOpened == 1, "13m1: the Settings tile fires its action — got \(settingsOpened)")
        check(strip.mode == .min, "13m2: …and folds the notch away rather than hosting")
        check(abs(strip.frame.height - minFrame.height) < 1, "13m3: back at Min height after opening Settings")

        // 13o: a clickOnly module must not open on HOVER. This is the camera
        // mirror's contract and the most important assertion about it: opening
        // the module powers the camera and lights the hardware LED, so a cursor
        // crossing the launcher on its way somewhere else must never do it.
        // Once opened by a click it stays PINNED, so a stray exit cannot kill
        // the picture while you are looking at yourself in it.
        var cameraBuilt = 0
        strip.registerModule(NotchStrip.Module(id: "camera", glyph: "◉", title: "Camera", height: 120,
                                               make: { cameraBuilt += 1; return NSView() },
                                               clickOnly: true))
        strip.openPicker(); pump(0.3)
        let camIdx = strip.moduleCount - 1
        if let (panel, view) = strip.testSurface {
            func event(_ type: NSEvent.EventType, at p: NSPoint) -> NSEvent {
                NSEvent.mouseEvent(with: type, location: view.convert(p, to: nil),
                                   modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                   windowNumber: panel.windowNumber, context: nil,
                                   eventNumber: 0, clickCount: type == .leftMouseDown ? 1 : 0,
                                   pressure: type == .leftMouseDown ? 1 : 0)!
            }
            let tile = view.tileRect(camIdx)
            // Rest the cursor on it for longer than the 0.15s hover settle.
            view.mouseMoved(with: event(.mouseMoved, at: NSPoint(x: tile.midX, y: tile.midY))); pump(0.6)
            check(cameraBuilt == 0, "13o: hovering the camera tile does NOT build it (the LED stays off)")
            check(strip.mode == .picker, "13o2: …and the row stays open under the cursor")

            view.mouseDown(with: event(.leftMouseDown, at: NSPoint(x: tile.midX, y: tile.midY))); pump(0.4)
            check(cameraBuilt == 1, "13o3: a click DOES open it — built \(cameraBuilt)")
            var hosted = false
            if case .module(camIdx) = strip.mode { hosted = true }
            check(hosted, "13o3b: …hosted, not fired as an action")
            view.mouseExited(with: event(.mouseMoved, at: NSPoint(x: -50, y: -50))); pump(0.5)
            var stillHosted = false
            if case .module(camIdx) = strip.mode { stillHosted = true }
            check(stillHosted, "13o4: pinned — leaving does not tear the camera down mid-look")
        } else {
            check(false, "13o: no surface to hover the camera tile on")
        }
        strip.collapse(); pump(0.3)

        // 14: clicking OFF the notch collapses it, the way a menu closes — the
        // ✕ is a way out, not the only one. The monitors themselves need a
        // running app to deliver events, so this drives the decision behind
        // them with the three shapes a monitor reports: our own panel, a menu
        // riding above the status-bar level, and another app (nil).
        strip.openModule(0); pump(0.4)
        strip.clickedAway(in: strip.testSurface?.panel); pump(0.2)
        check(strip.frame.height > minFrame.height + 1, "14a: a click on the notch itself leaves it open")
        let menuish = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        menuish.level = .popUpMenu
        strip.clickedAway(in: menuish); pump(0.2)
        check(strip.frame.height > minFrame.height + 1, "14b: a click in a menu riding above the notch leaves it open")
        strip.clickedAway(in: nil); pump(0.4)
        check(abs(strip.frame.height - minFrame.height) < 1, "14c: a click in another app folds a module back to Min")
        // The pinned list is the other thing that used to outlive the cursor.
        strip.openList(source: 0); pump(0.4)
        check(strip.frame.height > minFrame.height + 1, "14d: list pinned open")
        let sibling = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10),
                              styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        sibling.level = .statusBar
        strip.clickedAway(in: sibling); pump(0.4)
        check(abs(strip.frame.height - minFrame.height) < 1, "14e: a click on another window of ours folds the list back to Min")
        strip.clickedAway(in: nil); pump(0.2)
        check(abs(strip.frame.height - minFrame.height) < 1, "14f: a click-away at Min is a no-op")

        // 15: hover-to-open. A module tile opens its module on hover (after a
        // short settle); and from a session LIST, the four-square launcher up in
        // the band opens the module row — the modules stay reachable from a list.
        strip.collapse(); pump(0.3)
        strip.openPicker(); pump(0.3)
        if let (panel, view) = strip.testSurface {
            func moveTo(_ p: NSPoint) {
                let ev = NSEvent.mouseEvent(with: .mouseMoved, location: view.convert(p, to: nil),
                                            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: panel.windowNumber, context: nil,
                                            eventNumber: 0, clickCount: 0, pressure: 0)!
                view.mouseMoved(with: ev)
            }
            let t1 = view.tileRect(1)
            moveTo(NSPoint(x: t1.midX, y: t1.midY)); pump(0.35)
            check({ if case .module(1) = strip.mode { return true } else { return false } }(),
                  "15a: hovering a module tile opens that module")
            // 15a3: a hover-opened (non-keyboard) module is transient — a genuine
            // leave folds it back to Min, like the session list.
            let outEv = NSEvent.mouseEvent(with: .mouseMoved,
                                           location: view.convert(NSPoint(x: -60, y: -60), to: nil),
                                           modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: panel.windowNumber, context: nil,
                                           eventNumber: 0, clickCount: 0, pressure: 0)!
            view.mouseExited(with: outEv); pump(0.4)
            check(strip.mode == .min, "15a3: a hover-opened module folds back on leave")
            strip.openPicker(); pump(0.2)
            // 15a2: hovering the Settings (action) tile must NOT open it — a
            // window-launching tile needs a deliberate click, not a hover.
            let before = settingsOpened
            strip.collapse(); pump(0.2); strip.openPicker(); pump(0.2)
            let sIdx = strip.moduleCount - 1
            let st = view.tileRect(sIdx)
            moveTo(NSPoint(x: st.midX, y: st.midY)); pump(0.35)
            check(strip.mode == .picker && settingsOpened == before,
                  "15a2: hovering the Settings tile does NOT open it")
            // 15b: from a session list, hovering the launcher opens the module row.
            strip.collapse(); pump(0.3)
            strip.openList(source: 0); pump(0.3)
            let g = view.listGridRect
            moveTo(NSPoint(x: g.midX, y: g.midY)); pump(0.35)
            check(strip.mode == .picker, "15b: the in-list launcher opens the module row on hover")
            // 15c: a LIST tile (Agent Pad) shows the agents list on hover, unpinned.
            strip.collapse(); pump(0.3)
            // Wired like the real tile: `open` (toggle the floating pad) is the
            // fallback when there is no list to show.
            var agentPadToggled = 0
            strip.registerModule(NotchStrip.Module(id: "agentpad", glyph: "◫", title: "Agent Pad", height: 0,
                                                   make: { NSView() }, open: { agentPadToggled += 1 },
                                                   list: "agents"))
            agentCount = 3
            strip.apply(master: true, enabled: ["agents"]); pump(0.3)
            strip.openPicker(); pump(0.3)
            let lt = view.tileRect(strip.moduleCount - 1)
            moveTo(NSPoint(x: lt.midX, y: lt.midY)); pump(0.35)
            check({ if case .list(0) = strip.mode { return true } else { return false } }(),
                  "15c: hovering the Agent Pad tile shows the agents list in the notch")
            view.mouseExited(with: outEv); pump(0.4)
            check(strip.mode == .min, "15c2: a hover-opened list folds back on leave")

            // 15c3-4: hover swaps BOTH ways. The agent list used to be a
            // one-way door — hoverModule's arm closures only acted on .picker
            // and .module, so with the list up, hovering any other tile fell
            // through and nothing moved. Every other module could hover-swap.
            // 15c2 left the notch at Min, so the row has to come back before a
            // tile rect means anything.
            strip.openPicker(); pump(0.3)
            let lt2 = view.tileRect(strip.moduleCount - 1)
            moveTo(NSPoint(x: lt2.midX, y: lt2.midY)); pump(0.45)
            // Once a panel is open those icons are the TAB row, so the rects
            // come from tabRect and the hover arrives via onTabHover.
            let tab0 = view.tabRect(0)
            moveTo(NSPoint(x: tab0.midX, y: tab0.midY)); pump(0.5)
            check({ if case .module(0) = strip.mode { return true } else { return false } }(),
                  "15c3: hovering a module tab FROM the list opens that module")
            let listTab = view.tabRect(strip.moduleCount - 1)
            moveTo(NSPoint(x: listTab.midX, y: listTab.midY)); pump(0.5)
            check({ if case .list(0) = strip.mode { return true } else { return false } }(),
                  "15c4: …and hovering the list tab from a module goes back to the list")
            view.mouseExited(with: outEv); pump(0.4)

            // 15d: nothing running. The launcher alone keeps the notch up — its
            // module row is a menu, and a menu that vanishes whenever no agent
            // is running is not one you can use.
            agentCount = 0
            recentCount = 0
            strip.refresh(); pump(0.4)
            check(strip.isVisible, "15d: no agents ⇒ the notch stays up for its modules")
            check(strip.placedMarks.count == 1 && strip.placedMarks.first?.source == 1,
                  "15d2: …as the four-square launcher alone (\(strip.placedMarks.count) mark(s))")
            check(strip.contentRectsInScreen.allSatisfy { !$0.intersects(field.notch) },
                  "15d3: …clear of the housing")
            // 15e: the Agent Pad tile with nothing to list must not open an empty
            // list — that folds the notch under the cursor mid-hover.
            strip.openPicker(); pump(0.3)
            moveTo(NSPoint(x: lt.midX, y: lt.midY)); pump(0.35)
            check(strip.mode == .picker, "15e: hovering Agent Pad with nothing running keeps the module row")
            // 15f: …a click opens the floating pad instead, as when the source is off.
            strip.openModule(strip.moduleCount - 1); pump(0.3)
            check(agentPadToggled == 1 && strip.mode == .min,
                  "15f: clicking it then opens the floating pad (toggled \(agentPadToggled))")
            // 15g: finished rows are something to list — Recent alone opens it.
            recentCount = 2
            strip.openPicker(); pump(0.3)
            moveTo(NSPoint(x: lt.midX, y: lt.midY)); pump(0.35)
            check({ if case .list(0) = strip.mode { return true } else { return false } }()
                  && strip.frame.height > field.notch.height,
                  "15g: no live agents, but Recent rows still open the list (h \(Int(strip.frame.height)))")
            recentCount = 0
            strip.collapse(); pump(0.3)
            // 15h: the master switch still takes it all away, launcher included.
            strip.apply(master: false, enabled: ["agents"]); pump(0.3)
            check(!strip.isVisible, "15h: master off ⇒ no window, even with modules")
            // 15i: master on but NO source switched on — the launcher alone must
            // still sit on the trailing shoulder (group 0 is the leading one),
            // still open the module row on a click, and its tiles still land.
            strip.apply(master: true, enabled: []); pump(0.4)
            let lone = strip.placedMarks
            let gx = strip.frame.minX + (lone.first?.rect.minX ?? 0)
            check(strip.isVisible && lone.count == 1 && gx > field.notch.maxX,
                  "15i: no sources ⇒ the launcher alone, right of the housing (x \(Int(gx)) vs \(Int(field.notch.maxX)))")
            if let (p2, v2) = strip.testSurface, let g = lone.first {
                func tap(_ pt: NSPoint) {
                    let ev = NSEvent.mouseEvent(with: .leftMouseDown, location: v2.convert(pt, to: nil),
                                                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: p2.windowNumber, context: nil,
                                                eventNumber: 0, clickCount: 1, pressure: 1)!
                    v2.mouseDown(with: ev)
                }
                tap(NSPoint(x: g.rect.midX, y: g.rect.midY)); pump(0.4)
                check(strip.mode == .picker, "15i2: …a click on it opens the module row")
                let t0 = v2.tileRect(0)
                tap(NSPoint(x: t0.midX, y: t0.midY)); pump(0.4)
                check({ if case .module(0) = strip.mode { return true } else { return false } }(),
                      "15i3: …and its tiles still open their module")
                strip.collapse(); pump(0.3)
            } else {
                check(false, "15i2: no surface")
            }
            strip.apply(master: true, enabled: ["agents"]); pump(0.3)
        } else {
            check(false, "15a: no surface")
        }
        strip.collapse(); pump(0.3)

        // 8: berth migration, including idempotence.
        let fake: [String: [String: Any]] = [
            "agent": ["anchor": "notchLeft", "mini": true, "open": true, "x": 12, "y": 616],
            "macro": ["anchor": "midLeft", "mini": false, "open": false],
        ]
        try? JSONSerialization.data(withJSONObject: fake).write(to: placementURL, options: .atomic)
        let moved = PadPlacement.migrateNotchAnchors()
        let agent = PadPlacement.load("agent")
        let macro = PadPlacement.load("macro")
        check(moved == ["agent"], "8a: only the berthed pad moved")
        check(agent?.anchor == .topLeft, "8b: notchLeft → topLeft")
        check(agent?.mini == true && agent?.open == true, "8c: mini/open rode along")
        check(macro?.anchor == .midLeft, "8d: the other pad is untouched")
        let again = PadPlacement.migrateNotchAnchors()
        check(again.isEmpty, "8e: migration is idempotent")

        print(failures == 0 ? "\nALL PASS" : "\n\(failures) FAILURE(S)")
        finish(failures == 0 ? 0 : 1)
    }

case "agentpad-preview":
    // Offscreen render of the Agent Pad for design checks (fake sessions in
    // every state; second row hovered). Flags: "light", "mini" (traffic strip).
    let out = args.count >= 2 ? args[1] : "agentpad-preview.png"
    let dark = !args.contains("light")
    let mini = args.contains("mini")
    MainActor.assumeIsolated {
        func fake(_ id: String, _ cwd: String, _ label: String, _ state: ClaudeSession.State,
                  _ detail: String, ageSec: Double,
                  branch: String = "", model: String = "", msgs: Int = 0, tokens: Int = 0) -> ClaudeSession {
            var s = ClaudeSession(id: id)
            s.cwd = cwd; s.label = label; s.state = state; s.detail = detail
            s.branch = branch; s.model = model; s.msgs = msgs; s.tokens = tokens
            s.stateChanged = Date().addingTimeInterval(-ageSec)
            return s
        }
        var codexRow = fake("codex-1", "/Users/dev/livevox", "Assess GridOps_Cal for refactors", .busy,
                            "Reading livevox/client.js", ageSec: 30, branch: "main", model: "GPT", msgs: 9, tokens: 14_100)
        codexRow.kind = "codex"
        var cursorRow = fake("cursor-1", "/dev/bees-bots-balance", "Chapter 2 improvements", .unseen, "cloud · ch02b-migrations", ageSec: 210)
        cursorRow.kind = "cursor"
        let sessions = AgentPad.triageSorted([
            fake("1", "/Users/dev/gridops-ft-kyaw", "Fix the daypart call columns rebuild", .busy,
                 "Editing css-report.js", ageSec: 45, branch: "fix/daypart-columns", model: "Sonnet", msgs: 41, tokens: 88_300),
            fake("2", "/Users/dev/grc-power-tools", "Snap points for macro and agent pads", .needsPermission,
                 "Bash: scripts/bundle.sh", ageSec: 12, branch: "main", model: "Opus", msgs: 28, tokens: 50_400),
            fake("3", "/Users/dev/libre-crm-cci", "I need to make a CRM for CCI", .idle,
                 "", ageSec: 300, branch: "feature/pipeline-sheet", model: "Opus", msgs: 12, tokens: 21_300),
            fake("4", "/Users/dev/grc-todo", "", .error, "rate_limit", ageSec: 660, branch: "main", model: "Haiku", msgs: 4, tokens: 900),
            fake("5", "/Users/dev/gridops-ft-njaw", "Reconcile the corr-index blanks", .idle,
                 "", ageSec: 90_000, branch: "main", model: "Sonnet", msgs: 133, tokens: 1_240_000),
            codexRow,
            cursorRow,
        ])
        let v = AgentPadView(dark: dark)
        v.configure(sessions: sessions, dark: dark, hotkeyName: "Option + Shift", hooksInstalled: true,
                    mini: mini)
        v.frame = NSRect(origin: .zero, size: v.fittingSize)
        if !mini { v.previewState(hoverRow: 2, hoverButton: nil) }
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { exit(1) }
        v.cacheDisplay(in: v.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: out)); print("wrote \(out)")
        }
    }

case "codex-scan-test":
    // Live verification: print the rows CodexWatcher derives from the REAL
    // ~/.codex store right now (title · state · age · cwd).
    let snaps = CodexWatcher.scan()
    for s in snaps {
        print("\(s.id)  state=\(s.state.label)  changed=\(Int(-s.changed.timeIntervalSinceNow))s ago  cwd=\(s.cwd)  title=\(s.title.isEmpty ? "(untitled)" : s.title)")
    }
    print("\(snaps.count) codex row(s)")

case "cursor-scan-test":
    // Live verification: print the rows CursorWatcher derives from the REAL
    // Cursor store right now.
    if let snaps = CursorWatcher.scan() {
        for s in snaps {
            print("\(s.id.prefix(40))  state=\(s.state.label)  changed=\(Int(-s.changed.timeIntervalSinceNow))s ago  cwd=\(s.cwd)  title=\(s.title)  detail=\(s.detail)")
        }
        print("\(snaps.count) cursor row(s)")
    } else {
        print("store unreadable (locked?)")
    }

case "grok-scan-test":
    // Live verification: print the rows GrokBotWatcher derives from the REAL
    // Grok Bot (Sand) store right now — names, states and counts only.
    if let snaps = GrokBotWatcher.scan() {
        for s in snaps {
            print("\(s.id.prefix(44))  state=\(s.state.label)  changed=\(Int(-s.changed.timeIntervalSinceNow) / 60)m ago  name=\(s.name)  detail=\(s.detail)")
        }
        print("\(snaps.count) grok row(s)")
    } else {
        print("store unreadable (mid-write?)")
    }

case "usage-test":
    // Live verification: print the provider quota the Agent Pad header would
    // show right now, straight from the real CodexBar CLI. A read spawns a
    // Claude session to scrape /usage, so this takes ~45s.
    MainActor.assumeIsolated {
        guard let bin = UsageReader.binaryPath else {
            print("no codexbar binary found — the ◔ header button stays hidden")
            exit(1)
        }
        print("reader: \(bin)")
        let reader = UsageReader.shared
        let done = DispatchSemaphore(value: 0)
        reader.onUpdate = { done.signal() }
        reader.refreshIfStale()
        // The fetch is deliberately off the main actor; pump the runloop rather
        // than blocking it, or the completion never lands.
        while done.wait(timeout: .now() + 0.05) == .timedOut {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        if reader.providers.isEmpty {
            print("no providers reporting")
        }
        for p in reader.providers {
            print("\(p.name)\(p.plan.isEmpty ? "" : " · \(p.plan)")")
            for w in p.windows {
                print("    \(w.label)  \(w.usedPercent)%  \(w.resetDescription)")
            }
            if p.windows.isEmpty, !p.error.isEmpty { print("    error: \(p.error)") }
        }
        print("fetched \(reader.ageDescription)")
    }

case "agentpad-server-test":
    // Smoke-test the hook pipeline without the UI: start the loopback server +
    // registry, print session states as events arrive, exit after N seconds.
    // Feed it with: sh claude-hook.sh SessionStart <port> <<< '<payload json>'
    // or a direct curl to http://127.0.0.1:<port>/hook.
    let port = args.count >= 2 ? Int(args[1]) ?? 8377 : 8377
    let seconds = args.count >= 3 ? Double(args[2]) ?? 10 : 10
    MainActor.assumeIsolated {
        let registry = ClaudeSessionRegistry()
        let server = ClaudeHookServer()
        registry.onChange = { sessions in
            for s in sessions {
                print("SESSION \(s.id) project=\(s.projectName) tty=\(s.tty) state=\(s.state.label) detail=\(s.detail)")
            }
            print("---")
        }
        server.onEvent = { obj in MainActor.assumeIsolated { registry.ingest(obj) } }
        guard server.start(port: port) else { print("BIND FAILED on \(port)"); exit(1) }
        print("listening on 127.0.0.1:\(port) for \(Int(seconds))s")
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        print("done")
    }

case "claude-hooks":
    // claude-hooks install|remove|status [--settings <path>] [--port <n>]
    // Test/admin for the Agent Pad hook entries in ~/.claude/settings.json.
    var settingsURL = ClaudeHooksInstaller.defaultSettingsURL
    var port = Config.load().agentPadPort
    var rest = Array(args.dropFirst(2))
    while let flag = rest.first {
        if flag == "--settings", rest.count >= 2 { settingsURL = URL(fileURLWithPath: rest[1]); rest.removeFirst(2) }
        else if flag == "--port", rest.count >= 2, let p = Int(rest[1]) { port = p; rest.removeFirst(2) }
        else { rest.removeFirst() }
    }
    switch args.count > 1 ? args[1] : "" {
    case "install":
        do { print(try ClaudeHooksInstaller.install(port: port, settings: settingsURL)) }
        catch { print("install failed: \(error.localizedDescription)"); exit(1) }
    case "remove":
        do { print(try ClaudeHooksInstaller.remove(settings: settingsURL)) }
        catch { print("remove failed: \(error.localizedDescription)"); exit(1) }
    case "status":
        print(ClaudeHooksInstaller.isInstalled(settings: settingsURL)
            ? "installed (\(settingsURL.path))" : "not installed (\(settingsURL.path))")
    default:
        print("usage: claude-hooks install|remove|status [--settings path] [--port n]"); exit(1)
    }

case "outlook-read":
    // Read-only: what the Macro Pad sees in New Outlook through Accessibility —
    // the message in front (sender, recipients, subject, body length) and the
    // folder list; a trailing word is resolved the way the Move search does it.
    guard AXIsProcessTrusted() else { print("this process isn't Accessibility-trusted"); exit(2) }
    let t0 = CFAbsoluteTimeGetCurrent()
    let msg = OutlookReader.currentMessage()
    let ms = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
    if let msg {
        print("message (\(ms)ms): from \(msg.fromName) <\(msg.fromAddress)>  to \(msg.recipients.joined(separator: ", "))")
        print("  subject: \(msg.subject)")
        let peek = String(msg.body.prefix(100)).replacingOccurrences(of: "\n", with: " ")
        print("  body: \(msg.body.count) chars — \(peek)…")
    } else {
        print("no message read (\(ms)ms) — Outlook not running, or nothing in the reading pane")
    }
    let t1 = CFAbsoluteTimeGetCurrent()
    let folders = OutlookReader.folders()
    let fms = Int((CFAbsoluteTimeGetCurrent() - t1) * 1000)
    print("folders (\(fms)ms): \(folders.count) — \(folders.prefix(12).joined(separator: ", "))\(folders.count > 12 ? ", …" : "")")
    if args.count >= 2 {
        print("resolve “\(args[1])” → \(OutlookReader.resolve(args[1], in: folders) ?? "no match")")
    }

case "outlook-picker-dump":
    // Opens Message ▸ Move ▸ Choose Folder… in Outlook, prints the picker's
    // Accessibility tree, then presses its Cancel. Run it when nobody is
    // typing in Outlook — the picker takes the keyboard while it is up.
    guard AXIsProcessTrusted() else { print("this process isn't Accessibility-trusted"); exit(2) }
    guard let ol = NSRunningApplication.runningApplications(withBundleIdentifier: OutlookReader.bundleID).first else {
        print("Outlook not running"); exit(1)
    }
    let pid = ol.processIdentifier
    let before = Inserter.focusedElement(pid: pid)
    let opened = Inserter.clickMenuItemMatching(pid: pid, path: ["Message", "Move"], name: "\u{0}no-such-folder\u{0}")
    print("menu: \(opened)")
    guard opened == .openedPicker else { print("picker did not open"); exit(1) }
    let focused = Inserter.waitForFocusedTextField(pid: pid, before: before, timeout: 2)
    print("search field focused: \(focused)")
    Thread.sleep(forTimeInterval: 0.4)
    let app = AXUIElementCreateApplication(pid)
    var sheet: AXUIElement?
    if let win = OutlookReader.element(app, kAXFocusedWindowAttribute) {
        sheet = (OutlookReader.attr(win, "AXSheets") as? [AXUIElement])?.first
        if sheet == nil, OutlookReader.str(win, kAXSubroleAttribute) == "AXDialog" { sheet = win }
        if sheet == nil, let f = Inserter.focusedElement(pid: pid) { sheet = OutlookReader.element(f, "AXWindow") ?? win }
    }
    guard let root = sheet else { print("no sheet / dialog found"); exit(1) }
    var lines = 0
    var cancel: AXUIElement?
    func dump(_ e: AXUIElement, _ d: Int) {
        if lines > 160 || d > 16 { return }
        let r = OutlookReader.role(e)
        let t = OutlookReader.text(e)
        if r == "AXButton", t.localizedCaseInsensitiveContains("cancel"), cancel == nil { cancel = e }
        if !t.isEmpty || ["AXTable", "AXOutline", "AXList", "AXTextField", "AXSheet", "AXWindow"].contains(r) {
            print("\(String(repeating: "  ", count: d))\(r)\(OutlookReader.str(e, kAXSubroleAttribute).map { "/" + $0 } ?? ""): \(String(t.prefix(100)))")
            lines += 1
        }
        for c in OutlookReader.children(e) { dump(c, d + 1) }
    }
    dump(root, 0)
    if let cancel { print("pressing Cancel: \(AXUIElementPerformAction(cancel, kAXPressAction as CFString) == .success)") }
    else { print("no Cancel button found — AXCancel: \(AXUIElementPerformAction(root, "AXCancel" as CFString) == .success)") }

case "folder-memory-test":
    // The sender → folder memory on a scratch database, plus folder-name
    // resolution: exact sender beats a busier domain sibling, counts rank,
    // unknown senders fall back to their domain, exact > prefix > substring.
    let path = NSTemporaryDirectory() + "pt-folder-memory-\(getpid()).sqlite"
    let s = Store(path: path)
    s.rememberFolder(sender: "a@amwater.com", folder: "NJAW")
    s.rememberFolder(sender: "a@amwater.com", folder: "NJAW")
    s.rememberFolder(sender: "b@amwater.com", folder: "KYAW")
    s.rememberFolder(sender: "b@amwater.com", folder: "KYAW")
    s.rememberFolder(sender: "b@amwater.com", folder: "KYAW")
    s.rememberFolder(sender: "c@dialai.ca", folder: "APS")
    var pass = true
    func check(_ name: String, _ ok: Bool) { print("\(ok ? "PASS" : "FAIL") \(name)"); if !ok { pass = false } }
    let a = s.rememberedFolders(sender: "a@amwater.com")
    check("exact sender wins over a busier domain sibling (a → NJAW first)", a.first?.folder == "NJAW")
    check("domain sibling still listed second (a → KYAW second)", a.count == 2 && a[1].folder == "KYAW")
    check("unknown sender falls back to its domain, busiest first (→ KYAW)", s.rememberedFolders(sender: "new@amwater.com").first?.folder == "KYAW")
    check("unrelated domain sees nothing", s.rememberedFolders(sender: "z@example.com").isEmpty)
    check("case-insensitive sender (C@DialAI.ca → APS)", s.rememberedFolders(sender: "C@DialAI.ca").first?.folder == "APS")
    check("empty sender → nothing", s.rememberedFolders(sender: "").isEmpty)
    check("resolve: exact beats prefix", OutlookReader.resolve("aps", in: ["APS Archive", "APS"]) == "APS")
    check("resolve: shortest prefix match", OutlookReader.resolve("con", in: ["Conversation History", "Conference"]) == "Conference")
    check("resolve: substring fallback", OutlookReader.resolve("action", in: ["0_Actions", "Inbox"]) == "0_Actions")
    check("resolve: no match → nil", OutlookReader.resolve("zzz", in: ["Inbox"]) == nil)
    check("name/address split", OutlookReader.nameAndAddress(" Grace (APS Voice Agent), alerts@mail.dialai.ca, Presence Unknown") == ("Grace (APS Voice Agent)", "alerts@mail.dialai.ca"))
    // Learned Favorites: most recent first, a re-use moves a folder to the front, the limit caps.
    s.noteFolderUse(folder: "Conference")
    s.noteFolderUse(folder: "WOMS")
    s.noteFolderUse(folder: "Safety")
    s.noteFolderUse(folder: "Conference")
    check("recent folders: re-used folder moves to the front", s.recentFolders(limit: 8) == ["Conference", "Safety", "WOMS"])
    check("recent folders: limit caps", s.recentFolders(limit: 2) == ["Conference", "Safety"])
    check("recent folders: limit 0 = off", s.recentFolders(limit: 0).isEmpty)
    check("note ignores blank", { s.noteFolderUse(folder: "  "); return s.recentFolders(limit: 8).count == 3 }())
    try? FileManager.default.removeItem(atPath: path)
    print(pass ? "ALL GREEN" : "FAILURES")
    exit(pass ? 0 : 1)

case "doctor":
    let report = try! runBlocking { await Doctor.report() }
    print(report)

case "render-overlay":
    // Offscreen preview of the dictation pill for design checks.
    let out = args.count >= 2 ? args[1] : "overlay-preview.png"
    let dark = !(args.count >= 3 && args[2] == "light")
    let speaking = args.contains("speaking")
    let partial = args.contains("partial")
        ? "the field crew finished the meter exchange on Elm Street and headed"
        : nil
    MainActor.assumeIsolated {
        let content = OverlayPanel.buildContent(dark: dark, speaking: speaking, partial: partial,
                                                secure: args.contains("secure"))
        guard let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { exit(1) }
        content.cacheDisplay(in: content.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: out))
            print("wrote \(out)")
        }
    }

case "render-overlay-success":
    // Offscreen preview of the green Quick Capture confirmation.
    let out = args.count >= 2 ? args[1] : "overlay-success.png"
    let dark = !(args.count >= 3 && args[2] == "light")
    MainActor.assumeIsolated {
        let content = OverlayPanel.buildSuccessContent(dark: dark, text: args.count >= 4 ? args[3] : "Captured  Buy potting soil")
        guard let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { exit(1) }
        content.cacheDisplay(in: content.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: out)); print("wrote \(out)")
        }
    }

case "dict":
    let store = Store()
    switch args.count > 1 ? args[1] : "" {
    case "add":
        guard args.count >= 3 else { usage() }
        store.addDictTerm(args[2], misheard: args.count >= 4 ? args[3] : "")
        print("added: \(args[2])")
    case "rm":
        guard args.count >= 3 else { usage() }
        store.removeDictTerm(args[2])
        print("removed: \(args[2])")
    case "list":
        let entries = store.dictionary()
        if entries.isEmpty { print("(dictionary is empty — add terms with: grc-whisper dict add KYAW)") }
        for e in entries {
            print(e.misheard.isEmpty ? e.term : "\(e.term)  (misheard: \(e.misheard))")
        }
    default: usage()
    }

case "history":
    let n = args.count >= 2 ? Int(args[1]) ?? 10 : 10
    let store = Store()
    for entry in store.recentHistory(n) {
        print("[\(entry.timestamp)] \(entry.app)")
        print("  \(entry.polished)")
        if entry.polished != entry.raw { print("  (raw: \(entry.raw))") }
    }

case "strip-preview":
    // Live-render the ⌘Tab strip with REAL windows (exercises the SCK
    // thumbnail path), then save an offscreen PNG of the view.
    let out = args.count >= 2 ? args[1] : "strip-preview.png"
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
        var tiles: [SwitcherStrip.Tile] = []
        for w in list {
            guard tiles.count < 24,
                  let layer = w[kCGWindowLayer as String] as? Int, layer == 0,
                  let pid = w[kCGWindowOwnerPID as String] as? pid_t,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  (b["Width"] ?? 0) >= 120, (b["Height"] ?? 0) >= 90,
                  let wid = w[kCGWindowNumber as String] as? Int,
                  let running = NSRunningApplication(processIdentifier: pid),
                  running.bundleIdentifier != "com.grc.whisper" else { continue }
            let title = (w[kCGWindowName as String] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? running.localizedName ?? ""
            tiles.append(SwitcherStrip.Tile(pid: pid, windowID: CGWindowID(wid), title: title, icon: running.icon))
        }
        guard tiles.count >= 2 else { print("NOT ENOUGH WINDOWS (\(tiles.count))"); exit(1) }
        if args.contains("repeat") {  // exercise multi-row wrapping in the preview
            while tiles.count < 18 { tiles += tiles }
            tiles = Array(tiles.prefix(18))
        }
        let strip = SwitcherStrip()
        strip.present(tiles: tiles, highlight: 1, dark: false)
        RunLoop.main.run(until: Date().addingTimeInterval(2.0))  // let SCK captures land
        // Render the strip's content view offscreen.
        guard let panel = NSApp.windows.first(where: { $0.contentView is SwitcherStripView }),
              let v = panel.contentView,
              let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { print("NO STRIP VIEW"); exit(1) }
        v.cacheDisplay(in: v.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
        strip.dismiss()
        print("wrote \(out) (\(tiles.count) tiles)")
    }

case "capture-parse":
    // grc-whisper capture-parse "<text>" — test the inline field parser.
    guard args.count >= 2 else { print("usage: capture-parse \"text\""); exit(1) }
    let p = CaptureParse.parse(args.dropFirst().joined(separator: " "))
    print("title:    \(p.title)")
    print("priority: \(p.priority.isEmpty ? "(none)" : p.priority)")
    print("due:      \(p.due.isEmpty ? "(none)" : p.due)")
    print("context:  \(p.context.isEmpty ? "(none)" : p.context)")

case "newdoc":
    // grc-whisper newdoc <word|excel|text|rtf|markdown> <folder> — test doc creation.
    guard args.count >= 3, let type = NewDocTemplates.DocType.allCases.first(where: { $0.ext == args[1] || $0.rawValue.lowercased().hasPrefix(args[1].lowercased()) }) else {
        print("usage: newdoc <word|excel|text|rtf|markdown> <folder>"); exit(1)
    }
    do {
        let url = try NewDocTemplates.create(type, in: URL(fileURLWithPath: args[2], isDirectory: true))
        print("created \(url.path)")
    } catch {
        print("failed: \(error)"); exit(1)
    }

case "layout":
    // grc-whisper layout save|list|restore [id]  — test/admin for saved layouts.
    let store = Store()
    switch args.count > 1 ? args[1] : "" {
    case "save":
        let items = WindowLayouts.snapshot()
        let f = DateFormatter()
        f.dateFormat = "MMM d · h:mm a"
        store.addLayout(name: args.count > 2 ? args[2] : f.string(from: Date()), json: WindowLayouts.encode(items))
        print("saved \(items.count) windows")
    case "list":
        for l in store.layouts() {
            print("\(l.id)  \(l.name)  \(WindowLayouts.decode(l.json).count) windows  [\(l.timestamp)]")
        }
    case "restore":
        let all = store.layouts()
        let target = args.count > 2 ? all.first(where: { String($0.id) == args[2] }) : all.first
        guard let target else { print("no such layout"); exit(1) }
        let r = WindowLayouts.restore(WindowLayouts.decode(target.json))
        print("restored \(r.restored) of \(r.total)")
    default:
        print("usage: layout save [name] | list | restore [id]"); exit(1)
    }

default:
    usage()
}
