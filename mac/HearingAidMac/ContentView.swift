import CoreAudio
import SwiftUI

struct ContentView: View {
    @StateObject private var cleaner = LiveCleaner()

    var body: some View {
        VStack(spacing: 0) {
            header

            ListenDial(
                isRunning: cleaner.isRunning,
                room: cleaner.inputLevel,
                voice: cleaner.voiceHistory,
                action: toggle)
                .frame(width: 280, height: 280)
                .padding(.top, 20)

            Text(meta)
                .font(Theme.mono(11))
                .foregroundStyle(Theme.faint)
                .frame(height: 14)
                .padding(.top, 4)

            Segmented(cleanupOn: $cleaner.cleanupOn)
                .padding(.top, 24)

            BoostRow(boostDB: $cleaner.boostDB)
                .padding(.top, 20)

            DeviceCard(cleaner: cleaner)
                .padding(.top, 20)
        }
        .padding(24)
        .frame(width: 360)
        .background(Theme.canvas.ignoresSafeArea())
        .foregroundStyle(Theme.ink)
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
        HStack {
            Text("Hearing")
                .font(Theme.sans(13, .semibold))
            Spacer()
            HStack(spacing: 6) {
                Circle()
                    .fill(cleaner.isRunning ? Theme.ink : Theme.faint)
                    .frame(width: 6, height: 6)
                Text(cleaner.isRunning ? "Live" : "Idle")
                    .font(Theme.mono(11))
                    .foregroundStyle(Theme.muted)
            }
        }
        .padding(.top, 12)
    }

    /// One quiet line under the dial; empty when idle.
    private var meta: String {
        guard cleaner.isRunning else { return "" }
        if let ms = cleaner.delayMs { return "\(ms) ms" }
        return ""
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

/// A round Start/Stop button ringed by fine bars that follow the cleaned voice.
private struct ListenDial: View {
    let isRunning: Bool
    let room: Float
    let voice: [Float]
    let action: () -> Void

    var body: some View {
        ZStack {
            Canvas { context, size in
                let center = CGPoint(x: size.width / 2, y: size.height / 2)
                let radius: CGFloat = 70
                let count = voice.count
                for i in 0..<count {
                    let level = CGFloat(voice[count - 1 - i])
                    let angle = Double(i) / Double(count) * 2 * .pi - .pi / 2
                    let inner = radius + 16
                    let length = 2 + level * 44
                    var bar = Path()
                    bar.move(to: CGPoint(x: center.x + cos(angle) * inner, y: center.y + sin(angle) * inner))
                    bar.addLine(to: CGPoint(
                        x: center.x + cos(angle) * (inner + length), y: center.y + sin(angle) * (inner + length)))
                    let opacity = isRunning ? 0.18 + 0.82 * Double(level) : 0.12
                    context.stroke(
                        bar, with: .color(Theme.ink.opacity(opacity)),
                        style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                }
            }

            Button(action: action) {
                ZStack {
                    Circle()
                        .fill(isRunning ? Theme.ink : Theme.surface)
                    Circle()
                        .strokeBorder(isRunning ? Color.clear : Theme.border, lineWidth: 1)
                    Text(isRunning ? "Stop" : "Start")
                        .font(Theme.sans(14, .medium))
                        .foregroundStyle(isRunning ? Color.black : Theme.ink)
                }
                .frame(width: 140, height: 140)
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.space, modifiers: [])
            .scaleEffect(isRunning ? 1 + CGFloat(room) * 0.03 : 1)
            .animation(.easeOut(duration: 0.2), value: isRunning)
        }
    }
}

// MARK: - Controls

private struct Segmented: View {
    @Binding var cleanupOn: Bool
    @Namespace private var pill

    var body: some View {
        HStack(spacing: 2) {
            segment("Clean", value: true)
            segment("Raw", value: false)
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.border, lineWidth: 1))
    }

    private func segment(_ title: String, value: Bool) -> some View {
        let selected = cleanupOn == value
        return Button {
            withAnimation(.easeOut(duration: 0.15)) { cleanupOn = value }
        } label: {
            Text(title)
                .font(Theme.sans(12, .medium))
                .foregroundStyle(selected ? Theme.ink : Theme.muted)
                .frame(maxWidth: .infinity)
                .frame(height: 28)
                .background {
                    if selected {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Theme.raised)
                            .matchedGeometryEffect(id: "pill", in: pill)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct BoostRow: View {
    @Binding var boostDB: Double

    var body: some View {
        HStack(spacing: 12) {
            Text("Boost")
                .font(Theme.sans(12))
                .foregroundStyle(Theme.muted)
            Slider(value: $boostDB, in: 0...18, step: 1)
                .controlSize(.mini)
                .tint(Theme.ink)
            Text(boostDB == 0 ? "0 dB" : "+\(Int(boostDB)) dB")
                .font(Theme.mono(11))
                .foregroundStyle(Theme.muted)
                .frame(width: 44, alignment: .trailing)
        }
    }
}

/// Input and output in one bordered card, a hairline between them.
private struct DeviceCard: View {
    @ObservedObject var cleaner: LiveCleaner

    var body: some View {
        VStack(spacing: 0) {
            DeviceRow(
                title: "Input",
                devices: cleaner.inputs,
                selection: $cleaner.inputID,
                issue: cleaner.selectedInputIsBluetooth
                    ? "Bluetooth mics are call quality. Use the MacBook microphone." : nil,
                refresh: cleaner.refreshDevices)
            Rectangle().fill(Theme.border).frame(height: 1)
            DeviceRow(
                title: "Output",
                devices: cleaner.outputs,
                selection: $cleaner.outputID,
                issue: cleaner.selectedOutputIsSpeakers
                    ? "Speakers feed back into the mic. Use headphones." : nil,
                refresh: cleaner.refreshDevices)
        }
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.border, lineWidth: 1))
    }
}

private struct DeviceRow: View {
    let title: String
    let devices: [AudioDevice]
    @Binding var selection: AudioDeviceID?
    /// Shown only as a small amber dot with a tooltip, never as body text.
    let issue: String?
    let refresh: () -> Void
    @State private var open = false

    private var name: String {
        devices.first(where: { $0.id == selection })?.name ?? "None"
    }

    var body: some View {
        Button {
            refresh()
            open.toggle()
        } label: {
            HStack(spacing: 8) {
                Text(title)
                    .font(Theme.sans(12))
                    .foregroundStyle(Theme.muted)
                Spacer(minLength: 12)
                if issue != nil {
                    Circle().fill(Theme.warning).frame(width: 6, height: 6)
                }
                Text(name)
                    .font(Theme.sans(12, .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(Theme.faint)
            }
            .padding(.horizontal, 14)
            .frame(height: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(issue ?? "")
        .popover(isPresented: $open, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(devices) { device in
                    Button {
                        selection = device.id
                        open = false
                    } label: {
                        HStack {
                            Text(device.name)
                                .font(Theme.sans(12))
                            Spacer()
                            if device.id == selection {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 10, weight: .semibold))
                            }
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                if let issue {
                    Text(issue)
                        .font(Theme.sans(11))
                        .foregroundStyle(Theme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 10)
                        .padding(.top, 6)
                }
            }
            .padding(6)
            .frame(width: 260)
        }
    }
}

#Preview {
    ContentView()
        .preferredColorScheme(.dark)
}
