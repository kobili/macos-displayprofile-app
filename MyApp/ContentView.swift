import SwiftUI

/// Shows one settings tab per connected display.
struct ContentView: View {
    @Bindable var store: DisplayStore

    var body: some View {
        if store.displays.isEmpty {
            ContentUnavailableView("No Displays Available", systemImage: "display")
        } else {
            TabView(selection: $store.selectedDisplayID) {
                ForEach(store.displays) { display in
                    DisplaySettings(display: display, store: store)
                        .tabItem { Label(display.name, systemImage: display.icon) }
                        .tag(Optional(display.id))
                }
            }
            .padding(16)
        }
    }
}

/// Lists available modes and manages saved profiles for a single display.
private struct DisplaySettings: View {
    let display: ConnectedDisplay
    let store: DisplayStore
    @State private var selectedMode: DisplayMode?
    @State private var selectedProfileID: UUID?
    @State private var draft: DisplayProfile?
    @State private var pendingDelete: DisplayProfile?
    @State private var errorMessage: String?

    private var profiles: [DisplayProfile] { store.profiles(for: display.id) }
    private var selectedProfile: DisplayProfile? { profiles.first { $0.id == selectedProfileID } }
    // Start with the selected mode if it is still available, then fall back to the current mode.
    private var newProfileMode: DisplayMode? {
        if let selectedMode, display.modes.contains(selectedMode) { return selectedMode }
        return display.currentMode ?? display.modes.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Available Modes").font(.headline)
                    Spacer()
                    if let current = display.currentMode {
                        Text("Current: \(current.summary)")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }

                // The checkmark follows the hardware state independently of row selection.
                Table(display.modes, selection: $selectedMode) {
                    TableColumn("Active") { mode in
                        if mode == display.currentMode {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(Color.accentColor)
                                .accessibilityLabel("Current display mode")
                                .help("Current display mode")
                        }
                    }
                    .width(48)
                    TableColumn("Resolution", value: \.resolution).width(min: 95, ideal: 115)
                    TableColumn("Scaling", value: \.scaling).width(min: 120, ideal: 145)
                    TableColumn("Refresh Rate", value: \.refresh).width(min: 95, ideal: 110)
                    TableColumn("Framebuffer", value: \.framebuffer).width(min: 105, ideal: 130)
                }
                .overlay {
                    if display.modes.isEmpty {
                        Text("macOS reported no modes for this display.").foregroundStyle(.secondary)
                    }
                }
                .frame(minHeight: 145)
            }
            .frame(maxHeight: .infinity)

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Profiles").font(.headline)
                    Spacer()
                    Button("New Profile…", systemImage: "plus") {
                        guard let mode = newProfileMode else { return }
                        draft = DisplayProfile(displayID: display.id, name: "", mode: mode)
                    }
                    .disabled(newProfileMode == nil)
                }

                List(profiles, selection: $selectedProfileID) { profile in
                    HStack {
                        Text(profile.name).lineLimit(1)
                        if profile.isDefault == true {
                            Image(systemName: "lock")
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("Original display mode")
                                .help("The mode captured when Display Tool first saw this display.")
                        }
                        Spacer()
                        Text(profile.mode.summary)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if !display.modes.contains(profile.mode) {
                            Image(systemName: "exclamationmark.triangle")
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("Mode unavailable")
                                .help("This mode is currently unavailable on this display.")
                        }
                    }
                    .tag(profile.id)
                }
                .listStyle(.bordered)
                .overlay {
                    if profiles.isEmpty {
                        Text("Select a mode above, then choose New Profile.")
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(minHeight: 84, idealHeight: 110, maxHeight: 150)

                HStack {
                    HStack {
                        Button("Edit…") { draft = selectedProfile }
                        Button("Delete…") { pendingDelete = selectedProfile }
                    }
                    .disabled(selectedProfile?.isDefault == true)
                    Spacer()
                    Button("Apply Profile") {
                        guard let selectedProfile else { return }
                        perform { try store.apply(selectedProfile) }
                    }
                    .disabled(selectedProfile.map { !display.modes.contains($0.mode) } ?? true)
                }
                .disabled(selectedProfile == nil)
            }
        }
        .padding(16)
        .sheet(item: $draft) { profile in
            ProfileEditor(
                profile: profile, modes: display.modes,
                isNew: !profiles.contains { $0.id == profile.id }
            ) { saved in
                try store.save(saved)
                selectedProfileID = saved.id
            }
        }
        .alert("Delete Profile?", isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        ), presenting: pendingDelete) { profile in
            Button("Delete", role: .destructive) {
                perform {
                    try store.delete(profile)
                    selectedProfileID = nil
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { profile in
            Text("“\(profile.name)” will be removed from \(display.name).")
        }
        .alert("Display Tool", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func perform(_ operation: () throws -> Void) {
        do {
            try operation()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// Edits a draft so cancelling the sheet leaves the saved profile intact.
private struct ProfileEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var profile: DisplayProfile
    let modes: [DisplayMode]
    let isNew: Bool
    let save: (DisplayProfile) throws -> Void
    @State private var errorMessage: String?
    @FocusState private var isNameFocused: Bool

    private var trimmedName: String { profile.name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(isNew ? "New Display Profile" : "Edit Display Profile")
                .font(.title2.bold())

            Form {
                TextField("Name", text: $profile.name)
                    .focused($isNameFocused)
                Picker("Display mode", selection: $profile.mode) {
                    // Keep an unavailable saved mode visible until the user chooses a replacement.
                    if !modes.contains(profile.mode) {
                        Text("\(profile.mode.pickerLabel) (Unavailable)").tag(profile.mode)
                    }
                    ForEach(modes) { mode in
                        Text(mode.pickerLabel).tag(mode)
                    }
                }
            }

            if let errorMessage {
                Text(errorMessage).foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    do {
                        profile.name = trimmedName
                        try save(profile)
                        dismiss()
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(trimmedName.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 550)
        .onAppear { isNameFocused = true }
    }
}
