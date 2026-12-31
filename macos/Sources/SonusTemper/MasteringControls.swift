import SwiftUI

struct ToneControls: View {
    enum Section { case preset, adjustments }
    @Binding var settings: StudioProcessing
    let catalog: StudioCatalog?
    let section: Section

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if section == .preset {
            Picker("Tone preset", selection: Binding(get: { settings.preset }, set: { identifier in
                var next = settings
                next.preset = identifier
                next.bands = nil
                next.manualBands = []
                next.voicingEnabled = true
                next.eqBypass = false
                next.strength = 100
                next.width = nil
                settings = next
            })) {
                Text("None").tag("none")
                if let catalog {
                    let curatedPresets = catalog.presets.filter { $0.id.hasPrefix("album-v1/") }
                    if settings.preset != "none", !curatedPresets.contains(where: { $0.id == settings.preset }) {
                        if let legacy = catalog.presets.first(where: { $0.id == settings.preset }) {
                            Text("\(legacy.title) · Legacy").tag(legacy.id)
                        } else {
                            Text(settings.preset).tag(settings.preset)
                        }
                    }
                    ForEach(curatedPresets) { preset in
                        Text(preset.title).tag(preset.id)
                    }
                } else if settings.preset != "none" {
                    Text(settings.preset).tag(settings.preset)
                }
            }
            .disabled(catalog == nil)
            if let selected = catalog?.presets.first(where: { $0.id == settings.preset }),
               let description = selected.description, !description.isEmpty {
                Text(description).font(.caption).foregroundStyle(.secondary)
            }
            } else {
            Toggle("Override stereo width", isOn: overrideWidth)
            if let width = settings.width {
                Stepper(value: widthValue, in: 0.5...1.5, step: 0.05) {
                    Text("Stereo width: \(width, specifier: "%.2f")×")
                }
            }
            }
        }
    }

    private var overrideWidth: Binding<Bool> {
        Binding(
            get: { settings.width != nil },
            set: { settings.width = $0 ? (settings.width ?? 1) : nil }
        )
    }

    private var widthValue: Binding<Double> {
        Binding(get: { settings.width ?? 1 }, set: { settings.width = $0 })
    }
}

struct LoudnessControls: View {
    @Binding var settings: MasteringSettings
    let catalog: StudioCatalog?
    let preferredProfileID: String?
    let selectProfile: (StudioCatalog.Profile) -> Void

    private var matchingProfile: String {
        let matches = catalog?.profiles.filter {
            $0.lufs == settings.lufs && $0.peak.map { min(0, $0) } == settings.peak
        } ?? []
        return matches.first { $0.id == preferredProfileID }?.id ?? matches.first?.id ?? ""
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let catalog {
                Picker("Loudness profile", selection: Binding(
                    get: { matchingProfile },
                    set: { id in
                        guard let selected = catalog.profiles.first(where: { $0.id == id }) else { return }
                        selectProfile(selected)
                    }
                )) {
                    Text("Manual").tag("")
                    ForEach(catalog.profiles.filter { $0.lufs != nil && $0.peak != nil }) { profile in
                        Text(profile.title).tag(profile.id)
                    }
                }
            }
            Stepper(value: $settings.lufs, in: -70 ... -5, step: 0.5) {
                Text("Target: \(settings.lufs, specifier: "%.1f") LUFS")
            }
            Stepper(value: $settings.peak, in: -9...0, step: 0.1) {
                Text("True peak ceiling: \(settings.peak, specifier: "%.1f") dBTP")
            }
            Picker("Album balance", selection: $settings.balance) {
                Text("Shared gain").tag(MasteringSettings.Balance.album)
                Text("Per track").tag(MasteringSettings.Balance.track)
            }
            .pickerStyle(.segmented)
        }
    }

}
