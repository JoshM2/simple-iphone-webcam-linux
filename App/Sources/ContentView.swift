import Darwin
import AVFoundation
import SwiftUI
import UIKit

struct ContentView: View {
    @StateObject private var cam = CameraManager()
    @State private var dimmed = false
    @State private var savedBrightness: CGFloat = 0.5
    @State private var addresses: [String] = []

    var body: some View {
        ZStack {
            VStack(spacing: 14) {
                CameraPreview(session: cam.session,
                              rotation: cam.rotation.rawValue,
                              generation: cam.configGeneration)
                    .background(Color.black)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .frame(maxHeight: .infinity)

                status

                Picker("Camera", selection: $cam.camera) {
                    ForEach(CameraChoice.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)

                Picker("Resolution", selection: $cam.resolution) {
                    ForEach(ResolutionChoice.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)

                HStack {
                    Picker("Orientation", selection: Binding(
                        get: { cam.rotation.isPortrait },
                        set: { cam.rotation = RotationChoice(portrait: $0, upsideDown: cam.rotation.isUpsideDown) }
                    )) {
                        Text("Landscape").tag(false)
                        Text("Portrait").tag(true)
                    }
                    .pickerStyle(.segmented)

                    Toggle("Upside down", isOn: Binding(
                        get: { cam.rotation.isUpsideDown },
                        set: { cam.rotation = RotationChoice(portrait: cam.rotation.isPortrait, upsideDown: $0) }
                    ))
                    .toggleStyle(.button)
                }

                Button(action: dim) {
                    Label("Dim screen while streaming", systemImage: "moon.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
            .padding()

            if dimmed {
                Color.black
                    .ignoresSafeArea()
                    .overlay(
                        Text("\(cam.clientCount > 0 ? "Streaming" : "Waiting") — tap to wake")
                            .font(.footnote)
                            .foregroundColor(.white.opacity(0.25))
                    )
                    .onTapGesture(perform: undim)
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(dimmed)
        .persistentSystemOverlays(dimmed ? .hidden : .automatic)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            cam.start()
            addresses = NetworkInfo.ipv4Addresses()
        }
    }

    private var status: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Circle()
                    .fill(cam.clientCount > 0 ? Color.green : Color.orange)
                    .frame(width: 10, height: 10)
                Text(cam.clientCount > 0
                     ? "Streaming to \(cam.clientCount) client\(cam.clientCount == 1 ? "" : "s")"
                     : "Waiting for connection")
                    .font(.headline)
                Spacer()
                Button {
                    addresses = NetworkInfo.ipv4Addresses()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
            }
            Text(cam.serverStatus).font(.caption).foregroundColor(.secondary)
            Text("USB: python3 iphone-webcam.py")
                .font(.caption.monospaced())
            Toggle("Allow Wi-Fi connections", isOn: $cam.wifiEnabled)
                .font(.caption)
            if cam.wifiEnabled {
                HStack {
                    Text("Access code: \(cam.accessCode)")
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                    Spacer()
                    Button("New code", action: cam.regenerateAccessCode)
                        .font(.caption)
                }
                ForEach(addresses, id: \.self) { ip in
                    Text("Wi-Fi: python3 iphone-webcam.py --wifi \(ip) --code \(cam.accessCode)")
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                    Text("Test in a browser: http://\(ip):\(String(CameraManager.port))/\(cam.accessCode)")
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }
            }
            if let error = cam.errorMessage {
                Text(error).font(.caption).foregroundColor(.red)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func dim() {
        savedBrightness = UIScreen.main.brightness
        UIScreen.main.brightness = 0
        dimmed = true
    }

    private func undim() {
        UIScreen.main.brightness = savedBrightness
        dimmed = false
    }
}

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    let rotation: Int
    let generation: Int

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspect
        return view
    }

    func updateUIView(_ view: PreviewView, context: Context) {
        // Show the preview in the same orientation as the outgoing stream.
        if let conn = view.previewLayer.connection {
            let angle = CGFloat(rotation)
            if conn.isVideoRotationAngleSupported(angle) { conn.videoRotationAngle = angle }
        }
    }
}

enum NetworkInfo {
    /// IPv4 addresses of Wi-Fi (en*) and Personal Hotspot (bridge*) interfaces.
    static func ipv4Addresses() -> [String] {
        var result: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }

        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = ptr.pointee
            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: ifa.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("bridge") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count),
                           nil, 0, NI_NUMERICHOST) == 0 {
                result.append(String(cString: host))
            }
        }
        return result
    }
}
