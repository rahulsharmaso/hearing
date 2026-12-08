import CoreAudio
import SwiftUI

struct ContentView: View {
    @StateObject private var cleaner = LiveCleaner()

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.top, 34)

            ListenDial(
                isRunning: cleaner.isRunning,
                room: cleaner.inputLevel,
                voice: cleaner.voiceHistory,
                action: toggle)
                .frame(width: 320, height: 320)
                .padding(.top, 8)

            ModeSwitch(cleanupOn: $cleaner.cleanupOn)
                .padding(.top, 4)

            BoostSlider(boostDB: $cleaner.boostDB)
                .padding(.top, 22)
                .padding(.horizontal, 28)

            VStack(spacing: 8) {
                DeviceChip(
                    title: "Input", icon: "mic.fill",
                    devices: cleaner.inputs, selection: $cleaner.inputID)
                DeviceChip(
                    title: "Output", icon: "headphones",
                    devices: cleaner.outputs, selection: $cleaner.outputID)
                if cleaner.selectedInputIsBluetooth {
                    Hint("Bluetooth mics are call quality. Choose the MacBook microphone for input.")
                }
                if cleaner.selectedOutputIsSpeakers {
                    Hint("Speakers will feed back into the mic. Choose headphones for output.")
                }
            }
            .padding(.top, 24)
            .padding(.horizontal, 20)

            footer
                .padding(.horizontal, 24)
                .padding(.vertical, 16)
        }
        .frame(width: 400)
        .background(Theme.background.ignoresSafeArea())
        .alert("Something went wrong", isPresented: Binding(
            get: { cleaner.errorMessage != nil },
            set: { if !$0 { cleaner.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(cleaner.errorMessage ?? "")
        }
    }

    private var header: some View {
        VStack(spacing: 4) {
            Text("Hearing Aid")
                .font(Theme.rounded(20, .semibold))
            Text(cleaner.isRunning ? "Hearing voices, not noise" : "Clear speech in noisy rooms")
                .font(Theme.rounded(12))
                .foregroundStyle(.secondary)
                .animation(.easeInOut, value: cleaner.isRunning)
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(cleaner.isRunning ? Theme.accent : Color.white.opacity(0.25))
                .frame(width: 6, height: 6)
            Text(footerText)
                .font(Theme.rounded(11))
                .foregroundStyle(.secondary)
            Spacer()
            Button {
                cleaner.refreshDevices()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Refresh input and output devices")
        }
    }

    private var footerText: String {
        guard cleaner.isRunning else { return "Ready · press Space to start" }
        if let ms = cleaner.delayMs { return "Listening · \(ms) ms delay" }
        return "Listening"
    }

    private func toggle() {
        if cleaner.isRunning {
            cleaner.stop()
        } else {
            cleaner.start()
        }
    }
}

// MARK: - Dial

/// The centrepiece: a round listen button ringed by live bars of the cleaned voice,
/// with a soft halo that swells with the room's noise.
private struct ListenDial: View {
    let isRunning: Bool
    let room: Float
    let voice: [Float]
    let action: () -> Void

    var body: some View {
        ZStack {
            Canvas { context, size in
                let center = CGPoint(x: size.width / 2, y: size.height / 2)
                let radius = min(size.width, size.height) / 2 * 0.52

                // Room halo: grows with background noise.
                let halo = radius + 10 + CGFloat(room) * 46
                context.fill(
                    Path(ellipseIn: CGRect(x: center.x - halo, y: center.y - halo, width: halo * 2, height: halo * 2)),
                    with: .radialGradient(
                        Gradient(colors: [Color.white.opacity(isRunning ? 0.07 : 0.03), .clear]),
                        center: center, startRadius: radius, endRadius: halo))

                // Voice bars: the cleaned output over the last couple of seconds, newest at the top.
                let count = voice.count
                for i in 0..<count {
                    let level = CGFloat(voice[count - 1 - i])
                    let angle = Double(i) / Double(count) * 2 * .pi - .pi / 2
                    let inner = radius + 14
                    let length = 3 + level * radius * 0.5
                    var bar = Path()
                    bar.move(to: CGPoint(x: center.x + cos(angle) * inner, y: center.y + sin(angle) * inner))
                    bar.addLine(to: CGPoint(
                        x: center.x + cos(angle) * (inner + length), y: center.y + sin(angle) * (inner + length)))
                    let opacity = isRunning ? 0.25 + 0.75 * Double(level) : 0.12
                    context.stroke(
                        bar, with: .color(Theme.accent.opacity(opacity)),
                        style: StrokeStyle(lineWidth: 3, lineCap: .round))
                }
            }

            Button(action: action) {
                ZStack {
                    Circle()
                        .fill(isRunning
                              ? AnyShapeStyle(LinearGradient(
                                  colors: [Theme.accent, Theme.accentDeep],
                                  startPoint: .topLeading, endPoint: .bottomTrailing))
                              : AnyShapeStyle(Theme.surface))
                        .shadow(color: isRunning ? Theme.accent.opacity(0.45) : .clear, radius: 30)
                    Circle()
                        .strokeBorder(Theme.hairline, lineWidth: 1)
                    VStack(spacing: 8) {
                        Image(systemName: isRunning ? "ear.fill" : "ear")
                            .font(.system(size: 40, weight: .light))
                        Text(isRunning ? "Listening" : "Tap to listen")
                            .font(Theme.rounded(12, .medium))
                    }
                    .foregroundStyle(isRunning ? Color.black.opacity(0.75) : Color.white.opacity(0.9))
                }
                .frame(width: 150, height: 150)
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.space, modifiers: [])
            .scaleEffect(isRunning ? 1 + CGFloat(room) * 0.04 : 1)
            .animation(.spring(response: 0.4, dampingFraction: 0.7), value: isRunning)
        }
    }
}

// MARK: - Controls

/// Clean vs Raw, so the difference is one click away.
private struct ModeSwitch: View {
    @Binding var cleanupOn: Bool
    @Namespace private var selection

    var body: some View {
        HStack(spacing: 0) {
            option("Clean", on: true)
            option("Raw", on: false)
        }
        .padding(3)
        .background(Capsule().fill(Theme.surface))
        .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 1))
    }

    private func option(_ title: String, on value: Bool) -> some View {
        let selected = cleanupOn == value
        return Button {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { cleanupOn = value }
        } label: {
            Text(title)
                .font(Theme.rounded(12, .semibold))
                .foregroundStyle(selected ? Color.black.opacity(0.8) : Color.secondary)
                .frame(width: 72, height: 26)
                .background {
                    if selected {
                        Capsule()
                            .fill(value ? Theme.accent : Color.white.opacity(0.75))
                            .matchedGeometryEffect(id: "pill", in: selection)
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

private struct BoostSlider: View {
    @Binding var boostDB: Double

    var body: some View {
        VStack(spacing: 6) {
            HStack {
                Text("BOOST")
                    .font(Theme.rounded(9, .semibold))
                    .tracking(1.4)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(boostDB == 0 ? "Off" : "+\(Int(boostDB)) dB")
                    .font(Theme.rounded(11, .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 10) {
                Image(systemName: "speaker.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Slider(value: $boostDB, in: 0...18, step: 1)
                    .tint(Theme.accent)
                    .controlSize(.small)
                Image(systemName: "speaker.wave.3.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// A quiet card that shows the chosen device and opens a list to change it.
private struct DeviceChip: View {
    let title: String
    let icon: String
    let devices: [AudioDevice]
    @Binding var selection: AudioDeviceID?
    @State private var showingList = false

    private var currentName: String {
        devices.first(where: { $0.id == selection })?.name ?? "None"
    }

    var body: some View {
        Button {
            showingList.toggle()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title.uppercased())
                        .font(Theme.rounded(9, .semibold))
                        .tracking(1.4)
                        .foregroundStyle(.secondary)
                    Text(currentName)
                        .font(Theme.rounded(13, .medium))
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.surface))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showingList, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(devices) { device in
                    Button {
                        selection = device.id
                        showingList = false
                    } label: {
                        HStack {
                            Text(device.name)
                                .font(Theme.rounded(13))
                            Spacer()
                            if device.id == selection {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(Theme.accent)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(8)
            .frame(width: 280)
        }
    }
}

private struct Hint: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(Theme.rounded(11))
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
    }
}

#Preview {
    ContentView()
        .preferredColorScheme(.dark)
}
