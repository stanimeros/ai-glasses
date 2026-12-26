import SwiftUI

/// One screen: a circle that shows what's happening (tap it to talk), the glasses status, and settings.
struct ContentView: View {
    @EnvironmentObject var assistant: Assistant
    @State private var showSettings = false

    var body: some View {
        VStack(spacing: 28) {
            HStack {
                GlassesBadge(glasses: assistant.glasses)
                Spacer()
                Button { showSettings = true } label: {
                    Image(systemName: "gearshape").font(.title3).foregroundStyle(.secondary)
                }
            }

            Spacer()

            Button { assistant.press() } label: { Orb(phase: assistant.phase) }
                .buttonStyle(.plain)
                .scaleEffect(assistant.photo == nil ? 1 : 0.6)
                .animation(.spring, value: assistant.photo == nil)

            AlwaysOnButton(settings: assistant.settings)

            VStack(spacing: 10) {
                Text(caption).font(.headline).foregroundStyle(.secondary)
                if let photo = assistant.photo {
                    Image(uiImage: photo).resizable().scaledToFit()
                        .frame(maxHeight: 160).clipShape(RoundedRectangle(cornerRadius: 12))
                }
                if !assistant.heard.isEmpty {
                    Text("«\(assistant.heard)»").font(.body).multilineTextAlignment(.center)
                }
                if !assistant.answer.isEmpty {
                    Text(assistant.answer).font(.callout).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).lineLimit(4)
                }
                if let problem = assistant.problem {
                    Text(problem).font(.footnote).foregroundStyle(.orange).multilineTextAlignment(.center)
                }
            }
            .frame(minHeight: 140, alignment: .top)

            Spacer()
        }
        .padding(24)
        .sheet(isPresented: $showSettings) { SettingsView(settings: assistant.settings) }
        .onAppear { if assistant.settings.anthropicKey.isEmpty && !assistant.settings.usePC { showSettings = true } }
    }

    private var caption: String {
        switch assistant.phase {
        case .idle: return assistant.settings.alwaysOn ? "Paused" : "Tap to talk"
        case .listening: return "Listening"
        case .thinking: return "Thinking"
        case .speaking: return "Speaking"
        }
    }
}

private struct Orb: View {
    let phase: Assistant.Phase
    @State private var pulse = false

    var body: some View {
        Circle()
            .fill(RadialGradient(colors: [color.opacity(0.95), color.opacity(0.25)], center: .center, startRadius: 4, endRadius: 120))
            .frame(width: 190, height: 190)
            .scaleEffect(phase == .idle ? 1 : (pulse ? 1.08 : 0.94))
            .animation(phase == .idle ? .default : .easeInOut(duration: phase == .listening ? 0.5 : 0.9).repeatForever(), value: pulse)
            .onChange(of: phase) { _, _ in pulse.toggle() }
            .shadow(color: color.opacity(0.5), radius: 30)
    }

    private var color: Color {
        switch phase {
        case .idle: return .gray
        case .listening: return .blue
        case .thinking: return .purple
        case .speaking: return .green
        }
    }
}

/// Keeps listening after every reply.
private struct AlwaysOnButton: View {
    @ObservedObject var settings: Settings

    var body: some View {
        Button { settings.alwaysOn.toggle() } label: {
            Label("Always on", systemImage: settings.alwaysOn ? "mic.fill" : "mic.slash")
                .font(.subheadline)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(settings.alwaysOn ? Color.blue : Color.gray.opacity(0.25), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityValue(settings.alwaysOn ? "On" : "Off")
    }
}

private struct GlassesBadge: View {
    @ObservedObject var glasses: Glasses

    var body: some View {
        Button {
            if case .connected = glasses.status { return }
            glasses.disconnect()
            glasses.connect()
        } label: {
            HStack(spacing: 8) {
                Circle().fill(dot).frame(width: 9, height: 9)
                Text(label).font(.subheadline)
                if let b = glasses.battery { Text("\(b)%").font(.subheadline).foregroundStyle(.secondary) }
            }
        }
        .buttonStyle(.plain)
    }

    private var label: String {
        switch glasses.status {
        case .off: return "Connect"
        case .needsApproval: return "Approve in Meta AI"
        case .connecting: return "Connecting"
        case .connected: return "Glasses"
        case .failed: return "Reconnect"
        }
    }

    private var dot: Color {
        switch glasses.status {
        case .connected: return .green
        case .connecting, .needsApproval: return .yellow
        case .failed: return .red
        case .off: return .gray
        }
    }
}

struct SettingsView: View {
    @ObservedObject var settings: Settings
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Language", selection: $settings.language) {
                        ForEach(Language.allCases) { Text($0.name).tag($0) }
                    }
                }

                if !settings.usePC {
                    Section("Claude") {
                        SecureField("API key", text: $settings.anthropicKey)
                        Picker("Model", selection: $settings.model) {
                            ForEach(ClaudeModel.allCases) { Text($0.name).tag($0) }
                        }
                        Picker("Effort", selection: $settings.effort) {
                            ForEach(Effort.allCases) { Text($0.name).tag($0) }
                        }
                        Toggle("Web search", isOn: $settings.webSearch)
                    }
                }

                Section("Sound") {
                    Picker("Mic & speaker", selection: $settings.phoneAudio) {
                        Text("Glasses").tag(false)
                        Text("iPhone").tag(true)
                    }
                }

                Section("Voice") {
                    SecureField("ElevenLabs API key", text: $settings.elevenLabsKey)
                    Picker("Voice", selection: $settings.voice) {
                        ForEach(VoiceOption.elevenLabs(for: settings.language)) { Text($0.name).tag($0.id) }
                        Text(VoiceOption.apple.name).tag(VoiceOption.apple.id)
                    }
                }

                Section("Conversation") {
                    Picker("Pause to send", selection: $settings.pause) {
                        ForEach([0.5, 0.8, 1.1, 1.6], id: \.self) { Text("\($0.formatted()) s").tag($0) }
                    }
                    Picker("Memory", selection: $settings.memoryMinutes) {
                        ForEach([1, 5, 15, 60], id: \.self) { Text("\($0) min").tag($0) }
                    }
                    Toggle("Interrupt by voice", isOn: $settings.talkOver)
                    Toggle("Auto photo", isOn: $settings.lookWords)
                    if settings.lookWords {
                        Toggle("Instant photo", isOn: $settings.cameraReady)
                        Toggle("Wide photo (+2 s)", isOn: $settings.widePhotos)
                    }
                }

                Section("Beta") {
                    Toggle("Claude Code on PC", isOn: $settings.usePC)
                    if settings.usePC {
                        TextField("Address", text: $settings.pcAddress)
                            .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                        SecureField("Token", text: $settings.pcToken)
                    }
                }
            }
            .navigationTitle("Settings")
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}
