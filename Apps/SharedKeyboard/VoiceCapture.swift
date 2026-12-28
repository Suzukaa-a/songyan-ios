import UIKit
import WebKit

/// The visible meter and the microphone share one local page. The OS decides
/// whether capture is available in this process. No audio session runs between takes.
@MainActor
final class VoiceCapture: NSObject, WKUIDelegate, WKNavigationDelegate, WKScriptMessageHandler {
    enum Event {
        case samples(Data), completed, denied, unavailable
    }

    // A composition replaces the toolbar with candidates. Only its host may
    // reuse the empty meter. No message handler or stream stays attached.
    @MainActor
    final class Standby {
        private var idle: VoiceCapture?

        var available: Bool { idle?.reusable == true }

        func keep(_ source: VoiceCapture) {
            guard source.reusable, let page = source.page else { return }
            page.configuration.userContentController.removeScriptMessageHandler(forName: "mic")
            page.removeFromSuperview()
            idle = source
        }

        func take(in view: UIView) -> VoiceCapture? {
            defer { idle = nil }
            guard let idle, idle.reusable, let page = idle.page else { return nil }
            page.configuration.userContentController.add(idle, name: "mic")
            page.frame = view.bounds
            view.addSubview(page)
            return idle
        }

        func clear() { idle = nil }
    }

    private var page: WKWebView?
    private var loaded = false
    private var requested = false
    private var finishing = false
    var reusable: Bool { !requested && !failed && page != nil }
    private var receive: ((Event) -> Void)?
    private var failed = false

    private func send(_ event: Event) {
        if let receive { receive(event) } else { failed = true }
    }

    func prepare(in view: UIView) {
        let setup = WKWebViewConfiguration()
        setup.websiteDataStore = .nonPersistent()
        // The press belongs to the native button. The local worklet produces
        // silence and cannot receive a second tap to resume its audio context.
        setup.mediaTypesRequiringUserActionForPlayback = .video
        setup.userContentController.add(self, name: "mic")
        let page = WKWebView(frame: view.bounds, configuration: setup)
        self.page = page
        page.isUserInteractionEnabled = false
        page.isAccessibilityElement = false
        page.accessibilityElementsHidden = true
        page.isOpaque = false
        page.backgroundColor = .clear
        page.scrollView.backgroundColor = .clear
        page.scrollView.isScrollEnabled = false
        page.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        page.uiDelegate = self
        page.navigationDelegate = self
        view.addSubview(page)
        page.loadHTMLString(Self.meter, baseURL: Bundle.main.bundleURL)
    }

    private var barColor = "currentColor"

    func begin(accent: UIColor, receive: @escaping (Event) -> Void) {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        accent.getRed(&r, green: &g, blue: &b, alpha: &a)
        barColor = "rgb(\(Int(255 * r)),\(Int(255 * g)),\(Int(255 * b)))"
        self.receive = receive
        if failed {
            send(.unavailable)
            return
        }
        requested = true
        if loaded { run("begin('\(barColor)')") }
    }

    func finish() {
        finishing = true
        run("end()")
    }

    func discard() {
        // A cancellation at the recording limit can run inside the worklet's
        // completion callback. There is no second flush acknowledgement.
        guard requested else { return }
        // Drop the delivery closure before asking the worklet to flush. Until
        // its acknowledgement a new press must use a fresh capture source.
        receive = nil
        if !finishing { finish() }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            if let self, self.requested, self.receive == nil { self.close() }
        }
    }

    func close() {
        guard let page else { return }
        self.page = nil
        receive = nil
        page.configuration.userContentController.removeScriptMessageHandler(forName: "mic")
        page.stopLoading()
        if requested { page.setMicrophoneCaptureState(.none, completionHandler: nil) }
        page.removeFromSuperview()
    }

    private func run(_ command: String) {
        page?.evaluateJavaScript(command) { [weak self] _, error in
            if let self, self.page != nil, error != nil { self.send(.unavailable) }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === page else { return }
        loaded = true
        if requested { run("begin('\(barColor)')") }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if webView === page { send(.unavailable) }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if webView === page { send(.unavailable) }
    }

    func webView(
        _ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
        initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType
    ) async -> WKPermissionDecision {
        guard webView === page, requested, !finishing, receive != nil, webView.window != nil, frame.isMainFrame,
            origin.protocol == "file", type == .microphone
        else { return .deny }
        // WebKit's site prompt creates a UIAlertController, which terminates a keyboard extension.
        // Only the bundled meter during an active press can ask. iOS still controls microphone access.
        return .grant
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let page, page === message.webView, message.frameInfo.isMainFrame, requested,
            let value = message.body as? String
        else { return }
        switch value {
        case "denied": send(.denied)
        case "error": send(.unavailable)
        case "done":
            // The worklet has flushed and every track is stopped. Reuse only the
            // local page, never the stream, the permission decision or the sink.
            requested = false
            finishing = false
            let completed = receive
            receive = nil
            completed?(.completed)
        default:
            guard receive != nil else { return }
            guard value.utf8.count <= 2048, let pcm = Data(base64Encoded: value), !pcm.isEmpty else {
                send(.unavailable)
                return
            }
            send(.samples(pcm))
        }
    }

    // The worklet flushes the last partial frame before acknowledgement. Recording
    // is bounded here as well as in the native PCM reader, even if the UI is busy.
    private static let meter = #"""
        <!doctype html>
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline' data:; worker-src data:; style-src 'unsafe-inline'; connect-src 'none'; base-uri 'none'; form-action 'none'">
        <style>
        body{margin:0;color:transparent;display:flex;align-items:center;justify-content:center;height:100vh;gap:2px;overflow:hidden}
        i{width:2px;background:currentColor;height:4px;border-radius:2px;transition:height 80ms ease-out}
        @media(prefers-reduced-motion:reduce){i{transition:none}}
        </style>
        <body><i></i><i></i><i></i><i></i><i></i></body>
        <script>
        const post = data => window.webkit.messageHandlers.mic.postMessage(data);
        const bars = Array.from(document.querySelectorAll("i"));
        const code = `class Frames extends AudioWorkletProcessor {
         constructor() {
          super();
          this.block = new Int16Array(640);
          this.size = this.count = 0;
          this.port.onmessage = () => this.finish();
         }
         flush() {
          if (this.size) this.port.postMessage(this.block.slice(0,this.size));
          this.size = 0;
         }
         finish() {
          if (this.done) return;
          this.done = true;
          this.flush();
          this.port.postMessage("done");
         }
         process(inputs) {
          if (this.done) return false;
          const channel = inputs[0][0];
          if (!channel || !channel.length) return true;
          const first = this.count === 0;
          for (const value of channel) {
           this.block[this.size++] = Math.max(-32768,Math.min(32767,Math.round(value*32768)));
           if (++this.count === 960000) { this.finish(); return false; }
           if (this.count % this.block.length === 0) this.flush();
          }
          // Acknowledge real input on the first render quantum. Keep later
          // packets on the original 40 ms grid for the decoder.
          if (first) this.flush();
          return true;
         }
        }
        registerProcessor('frames',Frames);
        `;
        const moduleURL = "data:text/javascript;base64," + btoa(code);
        let stream, context, node, ended = true;
        function stopTracks() {
          if (stream) stream.getTracks().forEach(track => track.stop());
        }
        function end() {
          if (ended) return;
          ended = true;
          stopTracks();
          if (node) node.port.postMessage("flush");
        }
        function fail(error) {
          ended = true;
          stopTracks();
          if (context) context.close();
          post(error && error.name === "NotAllowedError" ? "denied" : "error");
        }
        function begin(color) {
          if (!navigator.mediaDevices || !window.AudioWorkletNode) return fail();
          ended = false;
          // The meter plays no audio to cancel. Let capture start while the
          // web process sets up its resampler and loads the worklet.
          const mic = navigator.mediaDevices.getUserMedia({audio:{channelCount:1,echoCancellation:false},video:false}).then(s => {
            stream = s;
            if (ended) stopTracks();
          });
          context = new AudioContext({sampleRate:16000});
          if (context.sampleRate !== 16000) return fail();
          const worklet = context.audioWorklet.addModule(moduleURL);
          Promise.all([worklet,mic,context.resume()]).then(() => {
            if (ended) return;
            stream.getAudioTracks()[0].onended = () => { if (!ended) fail(); };
            node = new AudioWorkletNode(context,'frames',{channelCount:1,channelCountMode:'explicit'});
            let first = true;
            node.port.onmessage = event => {
              if (event.data === "done") {
                ended = true;
                stopTracks();
                node.port.onmessage = null;
                node.disconnect();
                context.close();
                stream = context = node = null;
                document.body.style.removeProperty("color");
                bars.forEach(bar => bar.style.height = "4px");
                post("done");
                return;
              }
              if (first) {
                document.body.style.color = color;
                first = false;
              }
              const pcm = event.data;
              let peak = 0;
              for (const sample of pcm) peak = Math.max(peak,Math.abs(sample));
              bars.forEach((bar,i) => bar.style.height = (4+Math.min(1,peak/6000)*[3,9,14,8,4][i])+"px");
              post(btoa(String.fromCharCode(...new Uint8Array(pcm.buffer))));
            };
            context.createMediaStreamSource(stream).connect(node);
            node.connect(context.destination);
          }).catch(fail);
        }
        window.addEventListener("pagehide",end);
        document.addEventListener("visibilitychange",() => { if (document.hidden && !ended) fail(); });
        </script>
        """#
}
