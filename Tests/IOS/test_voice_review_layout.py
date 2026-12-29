"""Exercise the review panel on a booted test simulator, without recording audio.

    python3 Tests/IOS/test_voice_review_layout.py --simulator <dedicated UDID>

Requires a simulator SDK, swiftc and axe. Only the isolated harness is installed.
"""

import argparse
import json
import plistlib
import subprocess
import time
import uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
VIEW = ROOT / "Apps/SharedKeyboard/VoiceReviewView.swift"
STYLE = ROOT / "Apps/SharedKeyboard/KeyboardToolsStyle.swift"
CACHE = ROOT / ".scratch"
PROBE = r"""
import UIKit

// Keep the same flexible UIKit control footprint without opening a microphone.
struct VoiceToolbarButton: UIViewRepresentable {
    enum Target { case preview(during: VoiceTarget.Destination?, show: (String) -> Void) }
    let target: Target
    let tint: UIColor
    let surface: UIColor
    let ink: UIColor
    let accent: UIColor
    let replacingWord: Bool
    let onExpanded: (Bool) -> Void

    func makeUIView(context: Context) -> UIControl {
        let control = UIControl()
        control.isAccessibilityElement = true
        control.accessibilityTraits = .button
        control.accessibilityLabel = "按住重说"
        return control
    }
    func updateUIView(_ view: UIControl, context: Context) {}
}

enum VoiceTarget { struct Destination {} }

// The panel's own styles are compiled as they are; only the skin behind them is fixed.
struct KeyboardAppearance {
    struct Skin { struct Keycap { let borderWidth: CGFloat = 0 }; let keycap = Keycap() }
    let skin = Skin()
    let controlIconSize: Double = 18
    let accentForeground = Color.blue
    let uiAccentOnKey = UIColor.systemBlue
    func text(on role: String, secondary: Bool = false) -> UIColor {
        role == "accent" ? .white : secondary ? .secondaryLabel : .label
    }
    func color(_ role: String) -> Color { role == "accent" ? .blue : Color(uiColor: uiColor(role)) }
    func uiColor(_ role: String) -> UIColor { role == "key" ? .systemBackground : .systemGray4 }
    func font(_ size: Double) -> Font { .system(size: size) }
}
extension EnvironmentValues {
    @Entry var keyboardAppearance = KeyboardAppearance()
}
extension View {
    func keyboardChromePressTiming(isPressed: Bool) -> some View { self }
    func sharpCandidateScrollEdges() -> some View { self }
}
struct SkinKeyBackground: View {
    @Environment(\.keyboardAppearance) private var appearance
    let role: String
    var body: some View {
        RoundedRectangle(cornerRadius: 6).fill(appearance.color(role)).padding(3).allowsHitTesting(false)
    }
}
struct KeyboardPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}
typealias SymbolPanelPressStyle = KeyboardPressStyle

@main struct ReviewProbe: App {
    @State private var wide = false
    @State private var submitted = ""
    private let review = VoiceReview(
        text: "今天去开会，带好电脑。" + String(repeating: "别忘了带上充电宝。", count: 10),
        choices: [.init(start: 0, end: 2, replacement: "明天")])

    var body: some Scene {
        WindowGroup {
            VStack {
                Button("ReviewProbe") { wide.toggle() }
                Text(submitted)
                VoiceReviewView(
                    review: review, onLookup: { _ in [] },
                    onInsert: { submitted = String($0.prefix(5)); return true }, onCancel: {})
                    .frame(width: wide ? 720 : 225, height: wide ? 146 : 182)
                    .dynamicTypeSize(.accessibility3)
                    .scaleEffect(wide ? 0.5 : 1)
                    .frame(width: 360, height: 182)
            }
        }
    }
}
"""


def output(*args):
    return subprocess.check_output(args, text=True).strip()


def check(device):
    def walk(items):
        for item in items:
            yield item
            yield from walk(item.get("children") or [])

    def frames():
        tree = json.loads(output("axe", "describe-ui", "--udid", device))
        items = {
            n["AXLabel"]: n["frame"]
            for n in walk(tree)
            if n.get("AXLabel") and n.get("type") in ("Button", "StaticText")
        }
        if "ReviewProbe" not in items:
            raise RuntimeError("The isolated review probe is not in front.")
        return items

    def tap(label):
        f = frames()[label]
        x = round(f["x"] + f["width"] / 2)
        y = round(f["y"] + f["height"] / 2)
        output("axe", "tap", "--udid", device, "-x", str(x), "-y", str(y))
        time.sleep(0.25)

    tap("今天")
    row = frames()
    for label in ("取消", "撤销", "按住重说", "上屏", "删除"):
        area = row[label]
        assert min(area["width"], area["height"]) >= 43.99, (label, area)
    assert row["明天"]["x"] + row["明天"]["width"] <= row["按住重说"]["x"], row["明天"]
    # The choices sit between the title bar and the words, and nothing sits below the words.
    assert row["上屏"]["y"] < row["明天"]["y"] < row["今天"]["y"], row
    tap("ReviewProbe")
    wide = frames()
    assert wide["明天"]["y"] < wide["今天"]["y"], wide["今天"]
    tap("ReviewProbe")
    tap("明天")
    tap("上屏")
    assert "明天去开会" in frames()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--simulator", required=True, type=uuid.UUID)
    device = str(parser.parse_args().simulator).upper()
    token = uuid.uuid4().hex
    bundle = f"app.songyan.audit.VoiceReviewProbe.r{token}"
    app = CACHE / f"voice-review-{token}" / "ReviewProbe.app"
    app.mkdir(parents=True)
    source = app.parent / "Review.swift"
    model = ROOT / "Packages/VoiceKit/Sources/VoiceKit/VoiceReview.swift"
    source.write_text(
        model.read_text()
        + "\n"
        + VIEW.read_text().replace("import VoiceKit", "")
        + "\n"
        + STYLE.read_text().replace("import CandidateKit", "")
        + PROBE
    )
    info = dict(
        CFBundleIdentifier=bundle,
        CFBundleExecutable="ReviewProbe",
        CFBundleVersion="1",
        CFBundleShortVersionString="1.0",
        CFBundlePackageType="APPL",
        CFBundleName="ReviewProbe",
        MinimumOSVersion="17.0",
        UIDeviceFamily=[1, 2],
        UILaunchScreen={},
        UIApplicationSceneManifest=dict(UIApplicationSupportsMultipleScenes=False, UISceneConfigurations={}),
    )
    (app / "Info.plist").write_bytes(plistlib.dumps(info))
    sdk = output("xcrun", "--sdk", "iphonesimulator", "--show-sdk-path")
    output(
        "xcrun",
        "--sdk",
        "iphonesimulator",
        "swiftc",
        "-j",
        "1",
        "-parse-as-library",
        "-sdk",
        sdk,
        "-target",
        "arm64-apple-ios17.0-simulator",
        source,
        "-o",
        app / "ReviewProbe",
    )
    output("xcrun", "simctl", "install", device, app)
    try:
        output("xcrun", "simctl", "launch", device, bundle)
        time.sleep(1.5)
        check(device)
    finally:
        output("xcrun", "simctl", "uninstall", device, bundle)
        output("trash", app.parent)


if __name__ == "__main__":
    main()
