//  SettingsView.swift
//  StikDebug
//
//  Created by Stephen on 3/27/25.

import Darwin
import SwiftUI
import UIKit

private enum SettingsLinks {
    static let github = URL(string: "https://github.com/Omega-Omega-Omega/Omega-LocSim")!
    static let upstream = URL(string: "https://github.com/StikDebug/StikDebug")!
    static let pairingFileGuide = URL(string: "https://github.com/StikDebug/StikDebug-Guide/blob/main/pairing_file.md")!
    static let localDevVPN = URL(string: "https://apps.apple.com/us/app/localdevvpn/id6755608044")!
    static let discord = URL(string: "https://discord.gg/qahjXNTDwS")!
}

struct SettingsView: View {
    var onClose: (() -> Void)? = nil

    @ObservedObject private var tunnel = TunnelManager.shared
    @AppStorage("routeSpeedUsesMPH") private var usesMPH = true
    @AppStorage("keepAliveAudio") private var keepAliveAudio = true
    @AppStorage("keepAliveLocation") private var keepAliveLocation = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var hasPairingFile = false
    @State private var connecting = false
    @State private var showReplaceConfirmation = false
    @State private var isShowingPairingFilePicker = false
    @State private var isImportingFile = false
    @State private var importError: String?

    init(onClose: (() -> Void)? = nil) { self.onClose = onClose }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    connectionSummary
                    pairingActions
                } footer: {
                    if let importError {
                        SettingsFeedback(message: importError, isError: true)
                    } else if !hasPairingFile {
                        Text("Omega needs a pairing file for this device to simulate its location.")
                    } else if !tunnel.isConnected && !connecting {
                        Text("Turn on your local VPN, then tap Connect.")
                    }
                }
                .animation(OmegaMotion.detail(reduceMotion: reduceMotion), value: status)
                .animation(OmegaMotion.fade(reduceMotion: reduceMotion), value: importError)

                Section {
                    Picker(selection: $usesMPH) {
                        Text("US Imperial").tag(true)
                        Text("Metric").tag(false)
                    } label: {
                        Label("Units", systemImage: "ruler")
                    }
                    .accessibilityIdentifier("settings.units")
                } footer: {
                    Text(usesMPH ? "Miles, feet and miles per hour." : "Kilometers, meters and kilometers per hour.")
                        .contentTransition(.opacity)
                        .animation(OmegaMotion.fade(reduceMotion: reduceMotion), value: usesMPH)
                }

                backgroundSection

                Section {
                    NavigationLink {
                        AdvancedSettings()
                    } label: {
                        Label("Advanced", systemImage: "slider.horizontal.3")
                    }
                    NavigationLink {
                        AboutOmega()
                    } label: {
                        Label("Help & About", systemImage: "questionmark.circle")
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let onClose {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done", systemImage: "checkmark", action: onClose)
                            .labelStyle(.iconOnly)
                            .disabled(isImportingFile)
                    }
                }
            }
            .onAppear { refreshPairingFile() }
        }
        .interactiveDismissDisabled(isImportingFile)
        .onReceive(tunnel.$isConnected.dropFirst()) { _ in connecting = false }
        .onReceive(NotificationCenter.default.publisher(for: .pairingFileImported)) { _ in
            refreshPairingFile()
            importError = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("ShowPairingFilePicker"))) { _ in
            requestImport()
        }
        .fileImporter(
            isPresented: $isShowingPairingFilePicker,
            allowedContentTypes: PairingFileStore.supportedContentTypes
        ) { result in
            switch result {
            case .success(let url):
                importPairingFile(url)
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled { importError = error.localizedDescription }
            }
        }
    }

    private var status: String {
        if isImportingFile { return "Importing pairing file…" }
        if connecting { return "Connecting…" }
        if tunnel.isConnected { return "Connected" }
        return hasPairingFile ? "Pairing file saved" : "Pairing file needed"
    }

    private var connectionSummary: some View {
        let stacked = typeSize >= .xxLarge
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading))
            : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            HStack(spacing: 12) {
                Image("OmegaLocSimBrand")
                    .resizable().aspectRatio(contentMode: .fit)
                    .frame(width: 54, height: 54)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Omega LocSim").font(.headline)
                    HStack(spacing: 6) {
                        if connecting || isImportingFile {
                            ProgressView().controlSize(.small).accessibilityHidden(true)
                        } else if tunnel.isConnected {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green).accessibilityHidden(true)
                        }
                        Text(status).contentTransition(.opacity)
                    }
                    .font(.subheadline).foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("settings.connection")
            if hasPairingFile && !tunnel.isConnected && !isImportingFile && !connecting {
                if !stacked { Spacer(minLength: 0) }
                Button("Connect") {
                    connecting = true
                    tunnel.start()
                }
                .modifier(ConnectionButtonStyle())
                .controlSize(.large)
                .accessibilityIdentifier("settings.connect")
            }
        }
        .padding(.vertical, 6)
    }

    @ViewBuilder private var pairingActions: some View {
        Button(action: requestImport) {
            Label("Import Pairing File", systemImage: "doc.badge.plus")
        }
        .accessibilityIdentifier("settings.importPairing")
        .disabled(isImportingFile)
        .confirmationDialog("Replace the pairing file?", isPresented: $showReplaceConfirmation, titleVisibility: .visible) {
            Button("Choose File", role: .destructive) { isShowingPairingFilePicker = true }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Choosing a file replaces the one Omega uses. Only import a file you trust for this device.")
        }
    }

    private func refreshPairingFile() {
        hasPairingFile = FileManager.default.fileExists(atPath: PairingFileStore.url.path)
    }

    private func requestImport() {
        guard !isImportingFile else { return }
        refreshPairingFile()
        if hasPairingFile { showReplaceConfirmation = true }
        else { isShowingPairingFilePicker = true }
    }

    private func importPairingFile(_ url: URL) {
        importError = nil
        isImportingFile = true
        Task { @MainActor in
            defer { isImportingFile = false }
            do {
                // Files can download the chosen item from iCloud. Keep the sheet responsive.
                try await Task.detached(priority: .userInitiated) {
                    try PairingFileStore.importFromPicker(url)
                }.value
                refreshPairingFile()
                NotificationCenter.default.post(name: .pairingFileImported, object: nil)
                AccessibilityNotification.Announcement("Pairing file imported.").post()
                tunnel.restart()
                connecting = hasPairingFile && !tunnel.isConnected
            } catch {
                importError = "Couldn’t import the pairing file. \(error.localizedDescription)"
            }
        }
    }

    private var backgroundSection: some View {
        Section {
            Toggle(isOn: $keepAliveAudio) {
                Label("Silent Audio", systemImage: "speaker.slash")
            }
            .onChange(of: keepAliveAudio) { _, enabled in
                if !enabled, !keepAliveLocation {
                    keepAliveLocation = true
                    BackgroundLocationManager.shared.requestAuthorizationIfNeeded()
                }
                updateBackgroundServices()
            }

            Toggle(isOn: $keepAliveLocation) {
                Label("Background Location", systemImage: "location")
            }
            .onChange(of: keepAliveLocation) { _, enabled in
                if enabled {
                    BackgroundLocationManager.shared.requestAuthorizationIfNeeded()
                } else if !keepAliveAudio {
                    keepAliveAudio = true
                }
                updateBackgroundServices()
            }
        } header: {
            Text("Background Simulation")
        } footer: {
            Text("Silent audio and low-accuracy location updates help Omega keep running when you switch apps. At least one stays on.")
        }
    }

    private func updateBackgroundServices() {
        BackgroundAudioManager.shared.configurationDidChange()
        BackgroundLocationManager.shared.configurationDidChange()
    }
}

private struct ConnectionButtonStyle: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 26, *), !reduceTransparency {
            content.buttonStyle(.glass)
        } else {
            content.buttonStyle(.bordered)
        }
    }
}

private struct AdvancedSettings: View {
    private enum Field { case address, port }

    @AppStorage(UserDefaults.Keys.targetDeviceIP) private var targetDeviceIP = DeviceConnectionContext.defaultTargetIPAddress
    @AppStorage("TunnelRemotePairingPort") private var portOverride = ""
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focusedField: Field?
    @State private var address = ""
    @State private var port = ""
    @State private var automaticPort = "Discovering…"
    @State private var showDDIConfirmation = false
    @ObservedObject private var download = DiskImageDownload.shared

    private var trimmedAddress: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedPort: String { port.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var committedAddress: String { targetDeviceIP.isEmpty ? DeviceConnectionContext.defaultTargetIPAddress : targetDeviceIP }
    private var effectiveAddress: String { trimmedAddress.isEmpty ? DeviceConnectionContext.defaultTargetIPAddress : trimmedAddress }
    private var modified: Bool { effectiveAddress != committedAddress || trimmedPort != portOverride }
    private var addressValid: Bool {
        var value = in_addr()
        return inet_pton(AF_INET, effectiveAddress, &value) == 1
    }
    private var portValid: Bool { trimmedPort.isEmpty || (UInt16(trimmedPort) ?? 0) > 0 }

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Target Device IP").font(.subheadline).foregroundStyle(.secondary)
                    TextField(DeviceConnectionContext.defaultTargetIPAddress, text: $address)
                        .keyboardType(.numbersAndPunctuation)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focusedField, equals: .address)
                        .accessibilityLabel("Target Device IP")
                        .onSubmit { focusedField = .port }
                    if !addressValid && focusedField != .address {
                        SettingsFeedback(message: "Enter an IPv4 address, or clear the field to use the default.", isError: true)
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Remote Pairing Port").font(.subheadline).foregroundStyle(.secondary)
                    TextField(automaticPort, text: $port)
                        .keyboardType(.numberPad)
                        .focused($focusedField, equals: .port)
                        .accessibilityLabel("Remote Pairing Port")
                    if !portValid && focusedField != .port {
                        SettingsFeedback(message: "Use a port from 1 to 65535, or clear the field for automatic discovery.", isError: true)
                    }
                }
                Button("Use Defaults") {
                    focusedField = nil
                    address = DeviceConnectionContext.defaultTargetIPAddress
                    port = ""
                }
                .disabled(effectiveAddress == DeviceConnectionContext.defaultTargetIPAddress && trimmedPort.isEmpty)
            } header: {
                Text("Connection")
            } footer: {
                Text("Leave the port blank for automatic discovery. Tap Apply to reconnect with your changes.")
            }
            .animation(OmegaMotion.fade(reduceMotion: reduceMotion), value: focusedField)

            Section {
                Button { openAppFolder() } label: {
                    Label("Open App Folder", systemImage: "folder")
                }
                Button { showDDIConfirmation = true } label: {
                    Label("Redownload DDI", systemImage: "arrow.down.circle")
                }
                .disabled(download.running)
                .confirmationDialog("Redownload DDI files?", isPresented: $showDDIConfirmation, titleVisibility: .visible) {
                    Button("Redownload", role: .destructive) { download.start() }
                    Button("Cancel", role: .cancel) { }
                } message: {
                    Text("Omega will remove the existing developer disk image files before downloading replacements.")
                }
                if download.running {
                    ProgressView(value: download.progress) {
                        Text(download.status).font(.footnote)
                    }
                } else if !download.status.isEmpty {
                    SettingsFeedback(message: download.status, isError: download.failed)
                }
            } header: {
                Text("Files")
            } footer: {
                Text("If the developer disk image (DDI) can’t mount, try downloading it again.")
            }
            .animation(OmegaMotion.fade(reduceMotion: reduceMotion), value: download.running)
        }
        .navigationTitle("Advanced")
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Apply") {
                    focusedField = nil
                    targetDeviceIP = effectiveAddress
                    portOverride = trimmedPort
                    TunnelManager.shared.restart()
                }
                .disabled(!modified || !addressValid || !portValid)
            }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { focusedField = nil }
            }
        }
        .onAppear {
            address = committedAddress
            port = portOverride
        }
        .task {
            // Only discover when someone wants to inspect the advanced connection.
            let result = await Task.detached { RemotePairingPortResolver.discover() }.value
            guard !Task.isCancelled else { return }
            automaticPort = result.source == "Bonjour" ? "Bonjour (\(result.port))" : "Fallback (\(result.port))"
        }
    }

    private func openAppFolder() {
        guard let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let path = documentsURL.absoluteString.replacingOccurrences(of: "file://", with: "shareddocuments://")
        if let url = URL(string: path) { UIApplication.shared.open(url) }
    }
}

// Keep progress and the in-flight guard when navigating back or reopening Settings.
@MainActor
private final class DiskImageDownload: ObservableObject {
    static let shared = DiskImageDownload()
    @Published private(set) var running = false
    @Published private(set) var progress = 0.0
    @Published private(set) var status = ""
    @Published private(set) var failed = false

    func start() {
        guard !running else { return }
        running = true
        progress = 0
        failed = false
        status = "Preparing download…"
        Task {
            defer { running = false }
            do {
                try await redownloadDDI { progress, status in
                    Task { @MainActor in
                        guard self.running else { return }
                        self.progress = progress
                        self.status = status
                    }
                }
                status = "Developer disk image downloaded."
            } catch {
                failed = true
                status = "Couldn’t download the developer disk image. \(error.localizedDescription)"
            }
        }
    }
}

private struct SettingsFeedback: View {
    let message: String
    let isError: Bool

    var body: some View {
        Label {
            Text(message).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: isError ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                .foregroundStyle(isError ? .red : .green)
        }
        .font(.footnote)
        .foregroundStyle(.primary)
        .onAppear { AccessibilityNotification.Announcement(message).post() }
    }
}

private struct AboutOmega: View {
    private var versionFooter: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let process = ProcessInfo.processInfo
        let txm = process.isTXMOverridden ? "TXM (Override)" : (process.hasTXM ? "TXM" : "Non TXM")
        return "Omega LocSim \(version) • iOS \(UIDevice.current.systemVersion) • \(txm)"
    }

    var body: some View {
        Form {
            Section("Help") {
                Link(destination: SettingsLinks.pairingFileGuide) {
                    Label("Pairing File Guide", systemImage: "questionmark.circle")
                }
                Link(destination: SettingsLinks.localDevVPN) {
                    Label("Download LocalDevVPN", systemImage: "arrow.down.circle")
                }
                Link(destination: SettingsLinks.discord) {
                    Label("Discord Support", systemImage: "bubble.left.and.bubble.right")
                }
            }

            Section {
                Link("© OpenStreetMap contributors", destination: URL(string: "https://www.openstreetmap.org/copyright")!)
                Link("Road Data Backup & Privacy", destination: URL(string: "https://overpass.private.coffee/")!)
            } header: {
                Text("Road Data")
            } footer: {
                Text("With Online Road Details on, Omega sends coordinates for sections with limited coverage to Overpass or Private.coffee. These coordinates can reveal your trip. Speed and light estimates are for simulation only.")
            }

            Section {
                Link("Omega Source", destination: SettingsLinks.github)
                Link("Built on StikDebug", destination: SettingsLinks.upstream)
            } header: {
                Text("Open Source")
            } footer: {
                Text(versionFooter)
            }
        }
        .navigationTitle("Help & About")
        .navigationBarTitleDisplayMode(.inline)
    }
}
