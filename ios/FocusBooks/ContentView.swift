import SwiftUI
import WebKit
import AVFoundation
import MediaPlayer
import UIKit
import ARKit
import FoundationModels

/// Shared UI state driven by the web page (Kindle mode hides the status bar and goes edge-to-edge).
final class NativeUIState: ObservableObject {
    static let shared = NativeUIState()
    @Published var kindle = false
}

/// Estimates where the user is looking using ARKit face tracking (TrueDepth camera).
/// Reports the gaze point on the camera plane in metres; the web page calibrates it to the screen.
final class GazeTracker: NSObject, ARSessionDelegate {
    static let shared = GazeTracker()
    private let session = ARSession()
    private var sx: Float = 0
    private var sy: Float = 0
    private var primed = false
    private var lastSend: CFTimeInterval = 0
    var onSample: ((Float, Float) -> Void)?

    var isSupported: Bool { ARFaceTrackingConfiguration.isSupported }

    func start() {
        guard isSupported else { return }
        primed = false
        session.delegate = self
        session.run(ARFaceTrackingConfiguration(), options: [.resetTracking, .removeExistingAnchors])
    }

    func stop() {
        session.pause()
        onSample = nil
    }

    func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) {
        guard let face = anchors.compactMap({ $0 as? ARFaceAnchor }).first, face.isTracked,
              let frame = session.currentFrame else { return }
        let camInv = simd_inverse(frame.camera.transform)
        let target = camInv * (face.transform * SIMD4<Float>(face.lookAtPoint, 1))

        func hit(_ eye: simd_float4x4) -> SIMD2<Float>? {
            let o = camInv * (face.transform * eye * SIMD4<Float>(0, 0, 0, 1))
            let d = target - o
            guard abs(d.z) > 1e-5 else { return nil }
            let k = -o.z / d.z
            guard k > 0 else { return nil }
            return SIMD2<Float>(o.x + k * d.x, o.y + k * d.y)
        }
        guard let l = hit(face.leftEyeTransform), let r = hit(face.rightEyeTransform) else { return }
        let x = (l.x + r.x) / 2, y = (l.y + r.y) / 2
        if !primed { sx = x; sy = y; primed = true }
        sx += (x - sx) * 0.15
        sy += (y - sy) * 0.15

        let now = CACurrentMediaTime()
        if now - lastSend >= 0.05 {
            lastSend = now
            onSample?(sx, sy)
        }
    }
}

/// On-device chapter summaries via Apple Intelligence (FoundationModels, iOS 26+).
/// Long chapters are summarized in chunks, then the partial summaries are combined.
enum OnDeviceSummarizer {
    static func summarize(_ text: String) async -> String? {
        guard #available(iOS 26.0, *) else { return nil }
        return await run(text)
    }

    @available(iOS 26.0, *)
    private static func ask(_ prompt: String) async -> String? {
        guard case .available = SystemLanguageModel.default.availability else { return nil }
        let session = LanguageModelSession(instructions: "You write short, plain-language summaries of book chapters so a reader can remember what happened. Use only what is in the text. Do not add opinions.")
        do {
            let r = try await session.respond(to: prompt)
            let out = r.content.trimmingCharacters(in: .whitespacesAndNewlines)
            return out.isEmpty ? nil : out
        } catch {
            return nil
        }
    }

    @available(iOS 26.0, *)
    private static func run(_ text: String) async -> String? {
        let words = text.split(whereSeparator: { $0.isWhitespace })
        guard !words.isEmpty else { return nil }
        let chunk = 1100
        var parts: [String] = []
        var i = 0
        while i < words.count {
            let slice = words[i..<min(i + chunk, words.count)].joined(separator: " ")
            if let s = await ask("Summarize this passage in 1-2 sentences:\n\n\(slice)") { parts.append(s) }
            i += chunk
        }
        guard !parts.isEmpty else { return nil }
        while parts.count > 1 {
            var next: [String] = []
            var j = 0
            while j < parts.count {
                let group = parts[j..<min(j + 10, parts.count)].joined(separator: "\n")
                let final = parts.count <= 10
                let prompt = final
                    ? "These are summaries of consecutive parts of one chapter. Write a single summary of the whole chapter in 2-3 sentences:\n\n\(group)"
                    : "Combine these summaries of consecutive parts into 2 sentences:\n\n\(group)"
                if let s = await ask(prompt) { next.append(s) }
                j += 10
            }
            guard !next.isEmpty else { return parts.joined(separator: " ") }
            parts = next
        }
        return parts.first
    }
}

/// Native iOS WebView wrapper with continuous background & Lock Screen audio support.
struct FocusBooksWebView: UIViewRepresentable {
    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> WKWebView {
        configureAudioSession()
        UIApplication.shared.isIdleTimerDisabled = true
        BundleHTTPServer.shared.start()

        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.allowsAirPlayForMediaPlayback = true
        config.allowsPictureInPictureMediaPlayback = true

        // Inject into ALL frames (including cross-origin youtube.com/embed iframes!)
        // 1. Replaces document.createElement('video') inside youtube.com/embed with a native <audio>
        //    element (HTMLAudioElement) with video property shims so iOS WebKit C++ treats YouTube's
        //    stream as pure <audio> (which iOS WebKit NEVER suspends in background or Lock Screen!)
        // 2. Spoofs visibilityState/hidden & focus so YouTube JS never pauses on background/lock
        // 3. Guards HTMLMediaElement.prototype.pause unless user explicitly clicked Pause
        let backgroundAudioUnlockJS = """
        (function() {
          try {
            Object.defineProperty(document, 'hidden', { get: function() { return false; }, configurable: true });
            Object.defineProperty(document, 'webkitHidden', { get: function() { return false; }, configurable: true });
            Object.defineProperty(document, 'visibilityState', { get: function() { return 'visible'; }, configurable: true });
            Object.defineProperty(document, 'webkitVisibilityState', { get: function() { return 'visible'; }, configurable: true });
            document.hasFocus = function() { return true; };

            const blockedEvents = {
              visibilitychange: true,
              webkitvisibilitychange: true,
              pagehide: true,
              freeze: true,
              blur: true
            };

            const origDocAdd = document.addEventListener.bind(document);
            document.addEventListener = function(type, listener, options) {
              if (blockedEvents[type]) return;
              return origDocAdd(type, listener, options);
            };

            const origWinAdd = window.addEventListener.bind(window);
            window.addEventListener = function(type, listener, options) {
              if (blockedEvents[type]) return;
              return origWinAdd(type, listener, options);
            };

            const isYT = (window.location.hostname.indexOf('youtube.com') !== -1 || window.location.hostname.indexOf('youtube-nocookie.com') !== -1);
            if (isYT) {
              // Convert YouTube's <video> element into a native WebKit <audio> element so iOS WebKit's
              // C++ HTMLMediaElement::isVideo() returns false and NEVER suspends playback on Lock Screen!
              const origCreateElement = document.createElement.bind(document);
              document.createElement = function(tagName, options) {
                if (typeof tagName === 'string' && tagName.toLowerCase() === 'video') {
                  const audioEl = origCreateElement('audio', options);
                  try {
                    Object.defineProperty(audioEl, 'videoWidth', { get: function() { return 640; }, configurable: true });
                    Object.defineProperty(audioEl, 'videoHeight', { get: function() { return 360; }, configurable: true });
                    audioEl.width = 640;
                    audioEl.height = 360;
                    audioEl.playsInline = true;
                    audioEl.webkitPlaysInline = true;
                    audioEl.getVideoPlaybackQuality = function() {
                      return {
                        creationTime: performance.now(),
                        totalVideoFrames: Math.floor(performance.now() / 33),
                        droppedVideoFrames: 0,
                        corruptedVideoFrames: 0
                      };
                    };
                    audioEl.webkitEnterFullscreen = function() {};
                    audioEl.webkitExitFullscreen = function() {};
                  } catch (_) {}
                  return audioEl;
                }
                return origCreateElement(tagName, options);
              };

              window.__fbUserPlaying = false;

              origWinAdd('message', function(ev) {
                try {
                  if (typeof ev.data === 'string') {
                    if (ev.data.indexOf('playVideo') !== -1) {
                      window.__fbUserPlaying = true;
                    } else if (ev.data.indexOf('pauseVideo') !== -1 || ev.data.indexOf('stopVideo') !== -1) {
                      window.__fbUserPlaying = false;
                    }
                  }
                } catch (_) {}
              }, true);

              const origPause = HTMLMediaElement.prototype.pause;
              HTMLMediaElement.prototype.pause = function() {
                if (!window.__fbUserPlaying || this.ended) {
                  return origPause.apply(this, arguments);
                }
                return;
              };

              origDocAdd('pause', function(e) {
                const media = e.target;
                if (media && media instanceof HTMLMediaElement && !media.ended) {
                  if (window.__fbUserPlaying) {
                    setTimeout(function() {
                      try { media.play(); } catch (_) {}
                    }, 20);
                  }
                }
              }, true);
            }
          } catch (e) {}
        })();
        """

        let script = WKUserScript(
            source: backgroundAudioUnlockJS,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
        config.userContentController.addUserScript(script)
        config.userContentController.add(context.coordinator, name: "fbTTS")
        config.userContentController.add(context.coordinator, name: "fbKindle")
        config.userContentController.add(context.coordinator, name: "fbGaze")
        config.userContentController.add(context.coordinator, name: "fbDefine")
        config.userContentController.add(context.coordinator, name: "fbSummarize")

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.scrollView.backgroundColor = .black
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator


        context.coordinator.webView = webView
        context.coordinator.registerLifecycleObservers()

        let port = BundleHTTPServer.shared.port
        if let url = URL(string: "http://127.0.0.1:\(port)/index.html") {
            var request = URLRequest(url: url)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            webView.load(request)
        }

        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    private func configureAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [])
            try session.setActive(true)
        } catch {
            print("AVAudioSession error: \(error)")
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler, AVSpeechSynthesizerDelegate {
        weak var webView: WKWebView?
        private var bgTask: UIBackgroundTaskIdentifier = .invalid
        private var keepAlivePlayer: AVAudioPlayer?

        // Native TTS
        private let synth = AVSpeechSynthesizer()
        private var utteranceIDs: [ObjectIdentifier: Int] = [:]
        private var lastStartedID: Int?
        private var lastCharIndex = 0
        private var lastFinishedID: Int?
        private var queueDone = false
        private var lastQueuedID: Int?

        override init() {
            super.init()
            synth.delegate = self
        }

        func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
            if message.name == "fbSummarize" {
                guard let body = message.body as? [String: Any],
                      let id = (body["id"] as? NSNumber)?.intValue,
                      let text = body["text"] as? String else { return }
                Task { [weak self] in
                    let result = await OnDeviceSummarizer.summarize(text)
                    var json = "null"
                    if let result = result,
                       let data = try? JSONEncoder().encode(result),
                       let str = String(data: data, encoding: .utf8) { json = str }
                    await MainActor.run {
                        self?.webView?.evaluateJavaScript("window.__fbSummaryResult && window.__fbSummaryResult(\(id), \(json))")
                    }
                }
                return
            }
            if message.name == "fbDefine" {
                let term = (message.body as? String) ?? ""
                DispatchQueue.main.async { [weak self] in
                    guard !term.isEmpty else { return }
                    guard UIReferenceLibraryViewController.dictionaryHasDefinition(forTerm: term) else {
                        self?.webView?.evaluateJavaScript("window.__fbDefineMissing && window.__fbDefineMissing()")
                        return
                    }
                    let vc = UIReferenceLibraryViewController(term: term)
                    let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
                    var top = scene?.windows.first(where: { $0.isKeyWindow })?.rootViewController
                    while let presented = top?.presentedViewController { top = presented }
                    top?.present(vc, animated: true)
                }
                return
            }
            if message.name == "fbGaze" {
                let on = (message.body as? Bool) ?? ((message.body as? NSNumber)?.boolValue ?? false)
                if on {
                    guard GazeTracker.shared.isSupported else {
                        webView?.evaluateJavaScript("window.__fbGazeStatus && window.__fbGazeStatus('unsupported')")
                        return
                    }
                    AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                        DispatchQueue.main.async {
                            guard let self = self else { return }
                            if granted {
                                GazeTracker.shared.onSample = { [weak self] x, y in
                                    self?.webView?.evaluateJavaScript("window.__fbGazeRaw && window.__fbGazeRaw(\(x),\(y))")
                                }
                                GazeTracker.shared.start()
                                self.webView?.evaluateJavaScript("window.__fbGazeStatus && window.__fbGazeStatus('on')")
                            } else {
                                self.webView?.evaluateJavaScript("window.__fbGazeStatus && window.__fbGazeStatus('denied')")
                            }
                        }
                    }
                } else {
                    GazeTracker.shared.stop()
                }
                return
            }
            if message.name == "fbKindle" {
                let on = (message.body as? Bool) ?? ((message.body as? NSNumber)?.boolValue ?? false)
                DispatchQueue.main.async { NativeUIState.shared.kindle = on }
                return
            }
            guard message.name == "fbTTS", let body = message.body as? [String: Any],
                  let cmd = body["cmd"] as? String else { return }
            switch cmd {
            case "stop":
                stopSpeech()
            case "speak":
                stopSpeech()
                reactivateSession()
                let voiceID = body["voice"] as? String ?? ""
                let webRate = (body["rate"] as? Double) ?? 1.0
                let rate = Float(min(1.0, max(0.1, 0.5 + (webRate - 1.0) * 0.25)))
                let voice = (voiceID.isEmpty ? nil : AVSpeechSynthesisVoice(identifier: voiceID))
                    ?? AVSpeechSynthesisVoice(language: "en-US")
                for item in (body["items"] as? [[String: Any]]) ?? [] {
                    guard let id = (item["id"] as? NSNumber)?.intValue, let text = item["text"] as? String else { continue }
                    let u = AVSpeechUtterance(string: text)
                    u.rate = rate
                    u.voice = voice
                    utteranceIDs[ObjectIdentifier(u)] = id
                    lastQueuedID = id
                    synth.speak(u)
                }
            default: break
            }
        }

        private func stopSpeech() {
            utteranceIDs.removeAll()
            lastStartedID = nil
            lastCharIndex = 0
            lastFinishedID = nil
            queueDone = false
            lastQueuedID = nil
            if synth.isSpeaking || synth.isPaused { synth.stopSpeaking(at: .immediate) }
        }

        private func js(_ code: String) {
            DispatchQueue.main.async { [weak self] in
                guard UIApplication.shared.applicationState == .active else { return }
                self?.webView?.evaluateJavaScript("window.__fbTTS && window.__fbTTS.\(code)")
            }
        }

        func speechSynthesizer(_ s: AVSpeechSynthesizer, didStart u: AVSpeechUtterance) {
            guard let id = utteranceIDs[ObjectIdentifier(u)] else { return }
            lastStartedID = id; lastCharIndex = 0
            js("s(\(id))")
        }

        func speechSynthesizer(_ s: AVSpeechSynthesizer, willSpeakRangeOfSpeechString range: NSRange, utterance u: AVSpeechUtterance) {
            guard let id = utteranceIDs[ObjectIdentifier(u)] else { return }
            lastStartedID = id; lastCharIndex = range.location
            js("b(\(id),\(range.location))")
        }

        func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) {
            guard let id = utteranceIDs.removeValue(forKey: ObjectIdentifier(u)) else { return }
            lastFinishedID = id
            if id == lastQueuedID { queueDone = true }
            js("e(\(id))")
        }

        func registerLifecycleObservers() {
            setupSilentKeepAliveAudio()

            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleInterruption(_:)),
                name: AVAudioSession.interruptionNotification,
                object: nil
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleMediaServicesReset),
                name: AVAudioSession.mediaServicesWereResetNotification,
                object: nil
            )

            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleWillResignActive),
                name: UIApplication.willResignActiveNotification,
                object: nil
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleDidEnterBackground),
                name: UIApplication.didEnterBackgroundNotification,
                object: nil
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleWillEnterForeground),
                name: UIApplication.willEnterForegroundNotification,
                object: nil
            )
        }

        private func setupSilentKeepAliveAudio() {
            let sampleRate: Int = 8000
            let numSamples = sampleRate
            var wav = Data()

            let dataSize = numSamples * 2
            let fileSize = 36 + dataSize

            wav.append("RIFF".data(using: .ascii)!)
            wav.append(withUnsafeBytes(of: UInt32(fileSize).littleEndian) { Data($0) })
            wav.append("WAVEfmt ".data(using: .ascii)!)
            wav.append(withUnsafeBytes(of: UInt32(16).littleEndian) { Data($0) })
            wav.append(withUnsafeBytes(of: UInt16(1).littleEndian) { Data($0) })
            wav.append(withUnsafeBytes(of: UInt16(1).littleEndian) { Data($0) })
            wav.append(withUnsafeBytes(of: UInt32(sampleRate).littleEndian) { Data($0) })
            wav.append(withUnsafeBytes(of: UInt32(sampleRate * 2).littleEndian) { Data($0) })
            wav.append(withUnsafeBytes(of: UInt16(2).littleEndian) { Data($0) })
            wav.append(withUnsafeBytes(of: UInt16(16).littleEndian) { Data($0) })
            wav.append("data".data(using: .ascii)!)
            wav.append(withUnsafeBytes(of: UInt32(dataSize).littleEndian) { Data($0) })
            wav.append(Data(count: dataSize))

            do {
                let player = try AVAudioPlayer(data: wav, fileTypeHint: AVFileType.wav.rawValue)
                player.numberOfLoops = -1
                player.volume = 0.01
                player.prepareToPlay()
                self.keepAlivePlayer = player
            } catch {
                print("Silent keep-alive audio init error: \(error)")
            }
        }

        private func reactivateSession() {
            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .default, options: [])
                try session.setActive(true)
            } catch {
                print("AVAudioSession reactivate error: \(error)")
            }
        }

        @objc private func handleInterruption(_ note: Notification) {
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            if type == .ended {
                reactivateSession()
                keepAlivePlayer?.play()
            }
        }

        @objc private func handleMediaServicesReset() {
            reactivateSession()
            setupSilentKeepAliveAudio()
            keepAlivePlayer?.play()
        }

        @objc private func handleWillResignActive() {
            webView?.evaluateJavaScript("window.__fbBg = true")
            try? AVAudioSession.sharedInstance().setActive(true)
            keepAlivePlayer?.play()
        }

        @objc private func handleDidEnterBackground() {

            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .default, options: [])
                try session.setActive(true)
            } catch {}

            keepAlivePlayer?.play()
            webView?.evaluateJavaScript("window.__fbBg = true")

            if bgTask == .invalid {
                bgTask = UIApplication.shared.beginBackgroundTask(withName: "FocusBooksAudioKeepAlive") { [weak self] in
                    if let task = self?.bgTask, task != .invalid {
                        UIApplication.shared.endBackgroundTask(task)
                        self?.bgTask = .invalid
                    }
                }
            }
        }

        @objc private func handleWillEnterForeground() {
            if bgTask != .invalid {
                UIApplication.shared.endBackgroundTask(bgTask)
                bgTask = .invalid
            }
            UIApplication.shared.isIdleTimerDisabled = true
            try? AVAudioSession.sharedInstance().setActive(true)
            webView?.evaluateJavaScript("window.__fbBg = false; window.__fbResumeYT && window.__fbResumeYT()")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self = self else { return }
                if self.queueDone, let id = self.lastQueuedID {
                    self.webView?.evaluateJavaScript("window.__fbTTS && window.__fbTTS.r(\(id),0,true)")
                } else if let id = self.lastStartedID {
                    self.webView?.evaluateJavaScript("window.__fbTTS && window.__fbTTS.r(\(id),\(self.lastCharIndex),false)")
                }
            }
        }
    }
}

struct ContentView: View {
    @ObservedObject private var ui = NativeUIState.shared

    var body: some View {
        ZStack {
            (ui.kindle ? Color.white : Color.black).ignoresSafeArea()
            FocusBooksWebView()
                .ignoresSafeArea(.container, edges: ui.kindle ? .all : .bottom)
        }
        .statusBarHidden(ui.kindle)
        .preferredColorScheme(ui.kindle ? .light : .dark)
    }
}
