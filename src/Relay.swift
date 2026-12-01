import SwiftUI
import AppKit

enum MirrorQuality: String, CaseIterable {
    case balanced = "Balanced · up to 1440p / 30 fps"
    case detail = "High detail · up to 4K / 30 fps"
    case motion = "Smooth motion · 1080p / 60 fps"
    case standard = "Standard · 1080p / 30 fps"

    var arguments: [String] {
        switch self {
        case .balanced: return ["-h265", "-s", "2560x1440@60", "-fps", "30"]
        case .detail: return ["-h265", "-s", "3840x2160@60", "-fps", "30"]
        case .motion: return ["-s", "1920x1080@60", "-fps", "60"]
        case .standard: return ["-s", "1920x1080@60", "-fps", "30"]
        }
    }
}

final class Receiver: ObservableObject {
    private let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Relay")
    var executable: URL { root.appendingPathComponent("bin/uxplay") }
    @Published var installed = false
    @Published var busy = false
    @Published var listening = false
    @Published var message = "Connect your iPhone or iPad to the same Wi-Fi as this Mac."
    @Published var code = ""
    @Published var quality = MirrorQuality(rawValue: UserDefaults.standard.string(forKey: "mirrorQuality") ?? "") ?? .motion {
        didSet { UserDefaults.standard.set(quality.rawValue, forKey: "mirrorQuality") }
    }
    @Published var volume = 0.8
    private var process: Process?
    private var display: RelayDisplay?
    private var sessionDirectory: URL?
    func showOutput() { display?.window.orderFront(nil) }
    private func closeOutput() {
        display?.finish()
        display = nil
        if let sessionDirectory { try? FileManager.default.removeItem(at: sessionDirectory) }
        sessionDirectory = nil
    }
    @Published var previewStats = ""
    private var statsTimer: Timer?
    private var stream: FileHandle?
    init() { installed = FileManager.default.isExecutableFile(atPath: executable.path) }
    func start() {
        guard process == nil else { return }
        let setup = !installed
        let task = Process()
        let log = root.appendingPathComponent(setup ? "setup.log" : "receiver.log")
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try Data().write(to: log)
            stream = try FileHandle(forWritingTo: log)
            task.standardOutput = stream
            task.standardError = stream
            if setup {
                guard let script = Bundle.main.url(forResource:"setup",withExtension:"sh") else { throw CocoaError(.fileNoSuchFile) }
                task.executableURL = URL(fileURLWithPath:"/bin/bash")
                task.arguments = [script.path]
            } else {
                let config = AirPlayPassword(file: root.appendingPathComponent("wireless.conf"))
                code = try config.load()
                guard let plugins = Bundle.main.resourceURL?.appendingPathComponent("plugins") else { throw CocoaError(.fileNoSuchFile) }
                var environment = ProcessInfo.processInfo.environment
                environment["GST_PLUGIN_PATH"] = ([plugins.path] + [environment["GST_PLUGIN_PATH"]].compactMap { $0 }).joined(separator: ":")
                // Prefer VideoToolbox on Apple Silicon while retaining decodebin fallback.
                if environment["GST_PLUGIN_FEATURE_RANK"] == nil {
                    environment["GST_PLUGIN_FEATURE_RANK"] = "vtdec_hw:512"
                }
                let id = UUID().uuidString
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Relay-" + id)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                sessionDirectory = directory
                let signal = "studio.relay.frame." + id
                guard let output = RelayDisplay(directory: directory, signal: signal) else { throw CocoaError(.fileWriteUnknown) }
                display = output
                environment["RELAY_AUDIO_FILE"] = directory.appendingPathComponent("audio").path
                environment["RELAY_FRAME_FILE"] = directory.appendingPathComponent("video").path
                environment["RELAY_FRAME_SIGNAL"] = signal
                task.environment = environment
                task.executableURL = executable
                let videoSink = "queue max-size-buffers=15 max-size-bytes=0 max-size-time=0 ! videoflip video-direction=auto ! videoconvert ! video/x-raw,format=NV12 ! clocksync ! relayoutput ! fakesink"
                let audioSink = "audioconvert ! audioresample ! audio/x-raw,format=S16LE,layout=interleaved,rate=44100,channels=2 ! relayaudio"
                task.arguments = ["-rc",config.file.path,"-n","Relay","-nh","-vol",String(volume),"-vsync","0","-vs",videoSink,"-as",audioSink] + quality.arguments
            }
            task.terminationHandler = { [weak self] child in
                DispatchQueue.main.async {
                    guard let self, self.process === child else { return }
                    self.statsTimer?.invalidate()
                    self.closeOutput()
                    self.previewStats = ""
                    self.process = nil
                    self.busy = false
                    self.listening = false
                    self.code = ""
                    try? self.stream?.close()
                    self.stream = nil
                    self.installed = FileManager.default.isExecutableFile(atPath:self.executable.path)
                    if child.terminationStatus == 0 || (!setup && child.terminationReason == .uncaughtSignal) {
                        self.message = setup ? "Receiver installed. Click Start receiver." : "Receiver stopped."
                    } else {
                        self.message = setup ? "Setup failed. Open the setup log for details, then retry." : "Receiver stopped unexpectedly. Open the receiver log for details."
                    }
                }
            }
            try task.run()
            if !setup {
                statsTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                    guard let self else { return }
                    self.previewStats = self.display?.stats ?? ""
                }
            }
            process = task
            busy = setup
            listening = !setup
            message = setup ? "Installing the receiver and media components. This can take several minutes." : "On your iPhone, open Control Center → Screen Mirroring → Relay. If asked for an AirPlay password, enter the eight digits below."
        } catch {
            closeOutput()
            try? stream?.close()
            stream = nil
            code = ""
            message = error.localizedDescription
        }
    }
    func stop() { if process?.isRunning == true { process?.terminate() } }
    func openLog() {
        let file = root.appendingPathComponent(installed ? "receiver.log" : "setup.log")
        if FileManager.default.fileExists(atPath:file.path) { NSWorkspace.shared.open(file) }
    }
}

struct Panel: View {
    @ObservedObject var receiver: Receiver
    var body: some View {
        VStack(alignment:.leading,spacing:18) {
            Label("Relay",systemImage:"airplayvideo").font(.largeTitle.bold())
            Text("Wireless screen mirroring").font(.title3)
            Divider()
            Text(receiver.message).fixedSize(horizontal:false,vertical:true)
            if receiver.listening {
                if !receiver.previewStats.isEmpty { Text(receiver.previewStats).monospacedDigit() }
                Text("AirPlay password  \(receiver.code)").font(.title2.monospacedDigit())
                Button("Show stream window") { receiver.showOutput() }
                Text("In OBS or Meld, select the Relay • iPhone window. Capture Relay’s application audio for game sound.").foregroundStyle(.secondary)
            } else if receiver.installed {
                Picker("Video quality", selection: $receiver.quality) {
                    ForEach(MirrorQuality.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                Text("Smooth motion requests 60 fps for games. The output window follows your iPhone in portrait and landscape.").font(.callout).foregroundStyle(.secondary)
                HStack { Text("Starting volume"); Slider(value:$receiver.volume,in:0...1); Text("\(Int(receiver.volume*100))%").monospacedDigit() }
            } else if !receiver.busy {
                Text("One-time setup downloads UxPlay and its media components using Homebrew.").foregroundStyle(.secondary)
            }
            HStack {
                Button(receiver.listening ? "Stop receiver" : (receiver.busy ? "Installing…" : (receiver.installed ? "Start receiver" : "Set up wireless receiver"))) {
                    if receiver.listening { receiver.stop() } else { receiver.start() }
                }.buttonStyle(.borderedProminent).disabled(receiver.busy)
                if receiver.busy || receiver.message.contains("log") { Button("Open log") { receiver.openLog() } }
            }
        }.padding(26).frame(width:425).fixedSize(horizontal:false,vertical:true)
    }
}
final class AppDelegate: NSObject, NSApplicationDelegate {
    var receiver: Receiver?
    func applicationShouldTerminateAfterLastWindowClosed(_ sender:NSApplication)->Bool { true }
    func applicationWillTerminate(_ notification:Notification) { receiver?.stop() }
}
@main struct Relay: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject var receiver = Receiver()
    var body: some Scene {
        Window("Relay Wireless",id:"relay") {
            Panel(receiver:receiver).onAppear { delegate.receiver = receiver }
        }.windowResizability(.contentSize)
    }
}
