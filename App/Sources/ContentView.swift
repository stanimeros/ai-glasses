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

            VStack(spacing: 10) {
                Text(caption).font(.headline).foregroundStyle(.secondary)
                if let photo = assistant.photo {
                    Image(uiImage: photo).resizable().scaledToFit()
                        .frame(maxHeight: 160).clipShape(RoundedRectangle(cornerRadius: 12))
                }
                if !assistant.steps.isEmpty {
                    Text(assistant.steps.joined(separator: "  ›  "))
                        .font(.caption).foregroundStyle(.tertiary).multilineTextAlignment(.center)
                }
                if !assistant.heard.isEmpty {
                    Text("«\(assistant.heard)»").font(.body).multilineTextAlignment(.center)
                }
                if !assistant.answer.isEmpty {
                    Text(assistant.answer).font(.callout).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).lineLimit(8)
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
        .onAppear { if assistant.settings.anthropicKey.isEmpty { showSettings = true } }
    }

    private var caption: String {
        switch assistant.phase {
        case .idle: return "Πάτα στα γυαλιά ή εδώ"
        case .listening: return "Σε ακούω…"
        case .thinking: return "Σκέφτομαι…"
        case .speaking: return "Μιλάω"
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
        case .off: return "Σύνδεση γυαλιών"
        case .needsApproval: return "Έγκρινε στο Meta AI"
        case .connecting: return "Συνδέομαι…"
        case .connected: return "Γυαλιά"
        case .failed(let why): return why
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
                Section("Claude") {
                    SecureField("API key (sk-ant-…)", text: $settings.anthropicKey)
                }
                Section {
                    SecureField("ElevenLabs API key", text: $settings.elevenLabsKey)
                } header: { Text("Φωνή") } footer: {
                    Text("Χωρίς ElevenLabs key μιλάει η ελληνική φωνή της Apple.")
                }
            }
            .navigationTitle("Ρυθμίσεις")
            .toolbar { Button("Τέλος") { dismiss() } }
        }
    }
}
