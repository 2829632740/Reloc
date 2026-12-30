import SwiftUI
import UIKit

struct ConfigurationView: View {
    @ObservedObject var viewModel: RelocViewModel
    @ObservedObject private var pairing = DevicePairingCoordinator.shared
    @Environment(\.openURL) private var openURL
    @State private var copiedPrefsURL = false
    @State private var copiedPinCode = false
    @State private var showProxyRulesSheet = false
    @State private var sharedFileItem: SharedFileItem?

    var body: some View {
        NavigationStack {
            Form {
                transportAndPairingSection

                Section {
                    Stepper(value: $viewModel.intervalSeconds, in: 1.0...10.0, step: 0.5) {
                        Label {
                            Text(L10n.format("settings.nmea_interval", viewModel.intervalSeconds))
                                .monospacedDigit()
                        } icon: {
                            SettingsIconBadge(systemName: "timer", color: RelocTheme.accent)
                        }
                    }

                    Picker(selection: $viewModel.durationSeconds) {
                        Text(L10n.tr("settings.duration.continuous")).tag(0.0)
                        Text(L10n.format("settings.duration.seconds", 60)).tag(60.0)
                        Text(L10n.format("settings.duration.seconds", 180)).tag(180.0)
                        Text(L10n.format("settings.duration.seconds", 600)).tag(600.0)
                        Text(L10n.format("settings.duration.seconds", 1800)).tag(1800.0)
                        Text(L10n.format("settings.duration.hours", 1)).tag(3600.0)
                        Text(L10n.format("settings.duration.hours", 2)).tag(7200.0)
                        Text(L10n.format("settings.duration.hours", 4)).tag(14400.0)
                        Text(L10n.format("settings.duration.hours", 8)).tag(28800.0)
                    } label: {
                        Label {
                            Text(L10n.tr("settings.duration"))
                        } icon: {
                            SettingsIconBadge(systemName: "hourglass", color: .purple)
                        }
                    }

                    Toggle(isOn: $viewModel.gcj02CorrectionEnabled) {
                        Label {
                            Text(L10n.tr("settings.gcj02"))
                        } icon: {
                            SettingsIconBadge(systemName: "globe.asia.australia.fill", color: RelocTheme.emerald)
                        }
                    }

                    Toggle(isOn: $viewModel.microJitterEnabled) {
                        Label {
                            Text(L10n.tr("settings.micro_jitter"))
                        } icon: {
                            SettingsIconBadge(systemName: "dot.radiowaves.left.and.right", color: RelocTheme.amber)
                        }
                    }

                    Toggle(isOn: $viewModel.backgroundLocationIndicatorEnabled) {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L10n.tr("settings.dynamic_island.title"))
                                Text(
                                    viewModel.backgroundLocationIndicatorEnabled
                                        ? L10n.tr("settings.dynamic_island.on_hint")
                                        : (viewModel.isAlwaysLocationAuthorized
                                            ? L10n.tr("settings.dynamic_island.off_ready")
                                            : L10n.tr("settings.dynamic_island.off_need_always"))
                                )
                                .font(.caption)
                                .foregroundStyle(
                                    !viewModel.backgroundLocationIndicatorEnabled && !viewModel.isAlwaysLocationAuthorized
                                        ? RelocTheme.amber
                                        : .secondary
                                )
                            }
                        } icon: {
                            SettingsIconBadge(systemName: "platter.filled.top.iphone", color: .cyan)
                        }
                    }

                    Picker(selection: $viewModel.refreshCountdownPreset) {
                        ForEach(RefreshCountdownPreset.allCases) { preset in
                            Text(preset.title).tag(preset)
                        }
                    } label: {
                        Label {
                            Text(L10n.tr("settings.refresh_countdown.title"))
                        } icon: {
                            SettingsIconBadge(systemName: "clock.arrow.circlepath", color: .orange)
                        }
                    }

                    Button {
                        RelocTheme.hapticLight()
                        showProxyRulesSheet = true
                    } label: {
                        HStack {
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(L10n.tr("settings.proxy_rules.title"))
                                        .foregroundStyle(.primary)
                                    Text(L10n.tr("settings.proxy_rules.subtitle"))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            } icon: {
                                SettingsIconBadge(systemName: "shield.lefthalf.filled", color: RelocTheme.emerald)
                            }
                            Spacer()
                            Image(systemName: "chevron.forward")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .tint(.primary)

                    HStack(spacing: 10) {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L10n.tr("settings.background_mode.title"))
                                Text(
                                    viewModel.isAlwaysLocationAuthorized
                                        ? L10n.tr("settings.background_mode.always")
                                        : L10n.tr("settings.background_mode.upgrade_hint")
                                )
                                .font(.caption)
                                .foregroundStyle(viewModel.isAlwaysLocationAuthorized ? .secondary : RelocTheme.amber)
                            }
                        } icon: {
                            SettingsIconBadge(
                                systemName: "bolt.shield.fill",
                                color: viewModel.isAlwaysLocationAuthorized ? RelocTheme.emerald : RelocTheme.amber
                            )
                        }
                        Spacer()
                        if !viewModel.isAlwaysLocationAuthorized {
                            Button(L10n.tr("settings.background_mode.action")) {
                                viewModel.openAppSettings()
                            }
                            .font(.caption.weight(.semibold))
                            .buttonStyle(.borderless)
                            .foregroundStyle(RelocTheme.accent)
                        }
                    }
                } header: {
                    Text(L10n.tr("settings.section.location"))
                } footer: {
                    Text(L10n.tr("settings.background_mode.footer"))
                }

                Section {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L10n.tr("intent.start_favorite.title"))
                                .font(.subheadline.weight(.semibold))
                            Text(L10n.tr("settings.shortcuts.start_summary"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        SettingsIconBadge(systemName: "location.north.circle.fill", color: RelocTheme.accent)
                    }

                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L10n.tr("intent.start_route.title"))
                                .font(.subheadline.weight(.semibold))
                            Text(L10n.tr("settings.shortcuts.route_summary"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        SettingsIconBadge(systemName: "point.filled.topleft.down.curvedto.point.bottomright.up", color: RelocTheme.emerald)
                    }

                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L10n.tr("intent.start_coord.title"))
                                .font(.subheadline.weight(.semibold))
                            Text(L10n.tr("settings.shortcuts.coord_summary"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        SettingsIconBadge(systemName: "number.circle.fill", color: .teal)
                    }

                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L10n.tr("intent.stop.title"))
                                .font(.subheadline.weight(.semibold))
                            Text(L10n.tr("settings.shortcuts.stop_summary"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        SettingsIconBadge(systemName: "stop.circle.fill", color: RelocTheme.crimson)
                    }

                    Button {
                        if let url = URL(string: "shortcuts://") {
                            openURL(url)
                        }
                    } label: {
                        HStack {
                            Label {
                                Text(L10n.tr("settings.shortcuts.open_app"))
                                    .foregroundStyle(.primary)
                            } icon: {
                                SettingsIconBadge(systemName: "square.stack.3d.up.fill", color: .indigo)
                            }
                            Spacer()
                            Image(systemName: "arrow.up.forward")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }

                    Button {
                        UIPasteboard.general.string = "prefs:root=Privacy&path=LOCATION"
                        RelocTheme.hapticLight()
                        copiedPrefsURL = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                            copiedPrefsURL = false
                        }
                    } label: {
                        HStack {
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(L10n.tr("settings.shortcuts.copy_prefs_title"))
                                        .foregroundStyle(.primary)
                                    Text("prefs:root=Privacy&path=LOCATION")
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                        .environment(\.layoutDirection, .leftToRight)
                                }
                            } icon: {
                                SettingsIconBadge(systemName: "link", color: .gray)
                            }
                            Spacer()
                            if copiedPrefsURL {
                                Text(L10n.tr("settings.shortcuts.copied"))
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(RelocTheme.emerald)
                            } else {
                                Image(systemName: "doc.on.doc")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                } header: {
                    Text(L10n.tr("settings.section.shortcuts"))
                } footer: {
                    Text(L10n.tr("settings.shortcuts.footer"))
                }

                Section {
                    Picker(selection: $viewModel.appLanguage) {
                        ForEach(AppLanguage.allCases) { lang in
                            Text(lang.title).tag(lang)
                        }
                    } label: {
                        Label {
                            Text(L10n.tr("settings.language"))
                        } icon: {
                            SettingsIconBadge(systemName: "character.bubble.fill", color: .indigo)
                        }
                    }

                    Picker(selection: $viewModel.appearanceMode) {
                        ForEach(AppAppearanceMode.allCases) { m in
                            Text(m.title).tag(m)
                        }
                    } label: {
                        Label {
                            Text(L10n.tr("settings.appearance"))
                        } icon: {
                            SettingsIconBadge(systemName: "circle.lefthalf.filled", color: .gray)
                        }
                    }

                    Picker(selection: $viewModel.mapSource) {
                        ForEach(MapSource.allCases) { src in
                            Text(src.title).tag(src)
                        }
                    } label: {
                        Label {
                            Text(L10n.tr("settings.map_source"))
                        } icon: {
                            SettingsIconBadge(systemName: "globe.americas.fill", color: RelocTheme.accent)
                        }
                    }

                    if viewModel.mapSource == .appleNative {
                        Picker(selection: $viewModel.mapStyle) {
                            ForEach(MapDisplayStyle.allCases) { s in
                                Text(s.title).tag(s)
                            }
                        } label: {
                            Label {
                                Text(L10n.tr("settings.apple_map_style"))
                            } icon: {
                                SettingsIconBadge(systemName: "map.fill", color: RelocTheme.accent)
                            }
                        }
                    }
                } header: {
                    Text(L10n.tr("settings.section.appearance"))
                } footer: {
                    Text(L10n.tr("settings.appearance.footer"))
                }
                Section {
                    Button {
                        RelocTheme.hapticLight()
                        if let url = viewModel.exportBackupArchive() {
                            sharedFileItem = SharedFileItem(url: url)
                        }
                    } label: {
                        HStack {
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(L10n.tr("backup.action.export"))
                                        .foregroundStyle(.primary)
                                    Text(L10n.format("backup.export.summary", viewModel.favorites.count, viewModel.savedRoutes.count))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            } icon: {
                                SettingsIconBadge(systemName: "square.and.arrow.up", color: RelocTheme.accent)
                            }
                            Spacer()
                            Image(systemName: "chevron.forward")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .tint(.primary)

                    Button {
                        RelocTheme.hapticLight()
                        RelocDocumentPicker.present(kind: .backupOrGPX) { url in
                            if viewModel.importDataFile(from: url) {
                                RelocTheme.hapticSuccess()
                            }
                        }
                    } label: {
                        HStack {
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(L10n.tr("backup.action.import_any"))
                                        .foregroundStyle(.primary)
                                    Text(L10n.tr("backup.import.subtitle"))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            } icon: {
                                SettingsIconBadge(systemName: "square.and.arrow.down", color: RelocTheme.emerald)
                            }
                            Spacer()
                            Image(systemName: "chevron.forward")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .tint(.primary)
                } header: {
                    Text(L10n.tr("settings.section.backup"))
                } footer: {
                    Text(L10n.tr("settings.backup.footer"))
                }
            }
            .navigationTitle(L10n.tr("settings.title"))
            .navigationBarTitleDisplayMode(.inline)
            .sheet(item: $sharedFileItem) { item in
                ActivityShareSheet(url: item.url)
            }
            .sheet(isPresented: $showProxyRulesSheet) {
                AntiSnapbackRulesSheet()
            }
        }
    }

    @ViewBuilder
    private var transportAndPairingSection: some View {
        Section {
            Picker(selection: $viewModel.injectionTransportMode) {
                ForEach(InjectionTransportMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            } label: {
                Label {
                    Text(L10n.tr("settings.transport.mode_picker"))
                } icon: {
                    SettingsIconBadge(systemName: "cpu.fill", color: RelocTheme.accent)
                }
            }
            .disabled(viewModel.snapshot.isRunning)

            Text(viewModel.injectionTransportMode.subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)

            if viewModel.injectionTransportMode != .virtualAccessory {
                // Loopback IP
                HStack(spacing: 10) {
                    Label {
                        Text(L10n.tr("settings.transport.loopback_ip"))
                    } icon: {
                        SettingsIconBadge(systemName: "network", color: .teal)
                    }
                    Spacer()
                    TextField("10.7.0.1", text: $viewModel.loopbackHost)
                        .font(.subheadline.monospacedDigit())
                        .multilineTextAlignment(.trailing)
                        .keyboardType(.numbersAndPunctuation)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .environment(\.layoutDirection, .leftToRight)
                        .disabled(viewModel.snapshot.isRunning)
                        .frame(maxWidth: 135)
                }

                // Pairing Status Row
                HStack(spacing: 10) {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L10n.tr("settings.pairing.status_title"))
                            Text(
                                viewModel.pairingStatus.isLoaded
                                    ? (viewModel.cachedRemotePairingPort != nil
                                        ? L10n.format("settings.pairing.loaded_port_fmt", viewModel.pairingStatus.kind?.rawValue ?? "Remote Pairing", Int(viewModel.cachedRemotePairingPort!))
                                        : L10n.format("settings.pairing.loaded_fmt", viewModel.pairingStatus.kind?.rawValue ?? "Remote Pairing"))
                                    : L10n.tr("settings.pairing.not_loaded")
                            )
                            .font(.caption)
                            .foregroundStyle(viewModel.pairingStatus.isLoaded ? RelocTheme.emerald : RelocTheme.amber)
                        }
                    } icon: {
                        SettingsIconBadge(
                            systemName: viewModel.pairingStatus.isLoaded ? "checkmark.seal.fill" : "iphone.radiowaves.left.and.right",
                            color: viewModel.pairingStatus.isLoaded ? RelocTheme.emerald : RelocTheme.amber
                        )
                    }
                    Spacer()
                    if viewModel.pairingStatus.isLoaded && !viewModel.snapshot.isRunning && !pairing.isRunning {
                        Button(role: .destructive) {
                            RelocTheme.hapticLight()
                            viewModel.clearSavedPairing()
                        } label: {
                            Text(L10n.tr("common.clear"))
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.borderless)
                    }
                }

                // 1-Tap On-Device Pairing (iOS 27+)
                if !pairing.isRunning {
                    Button {
                        RelocTheme.hapticMedium()
                        viewModel.startOnDevicePairing()
                    } label: {
                        HStack {
                            Label {
                                Text(
                                    viewModel.pairingStatus.isLoaded
                                        ? L10n.tr("settings.pairing.repair_on_device")
                                        : L10n.tr("settings.pairing.pair_on_device")
                                )
                                .foregroundStyle(RelocTheme.accent)
                                .font(.subheadline.weight(.semibold))
                            } icon: {
                                SettingsIconBadge(systemName: "pip.enter", color: RelocTheme.accent)
                            }
                            Spacer()
                            Text(L10n.tr("settings.pairing.pip_badge"))
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(RelocTheme.accent.opacity(0.14), in: Capsule())
                                .foregroundStyle(RelocTheme.accent)
                        }
                    }
                    .disabled(viewModel.snapshot.isRunning || viewModel.isVerifyingConnection)
                }

                if pairing.isRunning || pairing.error != nil {
                    activePairingCard
                }

                // Import Existing Pairing File
                Button {
                    RelocTheme.hapticLight()
                    RelocDocumentPicker.present(kind: .pairingRecord) { url in
                        if viewModel.importPairingFileFromUI(url) {
                            RelocTheme.hapticSuccess()
                        }
                    }
                } label: {
                    HStack {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L10n.tr("settings.pairing.import_file"))
                                    .foregroundStyle(.primary)
                                Text(L10n.tr("settings.pairing.import_subtitle"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } icon: {
                            SettingsIconBadge(systemName: "doc.badge.plus", color: .indigo)
                        }
                        Spacer()
                        Image(systemName: "chevron.forward")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                .disabled(viewModel.snapshot.isRunning || pairing.isRunning)

                // Verify Connection
                Button {
                    RelocTheme.hapticLight()
                    viewModel.verifySelectedConnection()
                } label: {
                    HStack {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L10n.tr("settings.verify.button"))
                                    .foregroundStyle(.primary)
                                if let msg = viewModel.connectionVerificationMessage {
                                    Text(msg)
                                        .font(.caption)
                                        .foregroundStyle(
                                            viewModel.connectionVerificationSucceeded == true
                                                ? RelocTheme.emerald
                                                : (viewModel.connectionVerificationSucceeded == false ? RelocTheme.crimson : .secondary)
                                        )
                                }
                            }
                        } icon: {
                            SettingsIconBadge(
                                systemName: viewModel.connectionVerificationSucceeded == true ? "checkmark.circle.fill" : "bolt.horizontal.circle.fill",
                                color: viewModel.connectionVerificationSucceeded == true ? RelocTheme.emerald : RelocTheme.accent
                            )
                        }
                        Spacer()
                        if viewModel.isVerifyingConnection {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "play.fill")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                .disabled(viewModel.snapshot.isRunning || viewModel.isVerifyingConnection)
            }

            // Personalized DDI Cache Management (used by Official Developer Simulation & Auto fallback)
            if viewModel.injectionTransportMode == .developerSimulation || viewModel.injectionTransportMode == .auto {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L10n.tr("settings.ddi.title"))
                                Text(
                                    viewModel.ddiStatusMessage
                                        ?? (viewModel.isDDICached
                                            ? L10n.tr("ddi.status.cached_ready")
                                            : L10n.tr("settings.ddi.not_cached_hint"))
                                )
                                .font(.caption)
                                .foregroundStyle(viewModel.isDDICached ? RelocTheme.emerald : .secondary)
                            }
                        } icon: {
                            SettingsIconBadge(
                                systemName: "externaldrive.fill.badge.checkmark",
                                color: viewModel.isDDICached ? RelocTheme.emerald : .purple
                            )
                        }
                        Spacer()
                        if viewModel.isDownloadingDDI {
                            ProgressView().controlSize(.small)
                        } else if viewModel.isDDICached {
                            Button(role: .destructive) {
                                RelocTheme.hapticLight()
                                viewModel.clearDDICache()
                            } label: {
                                Text(L10n.tr("common.clear"))
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.borderless)
                        } else {
                            Button {
                                RelocTheme.hapticLight()
                                viewModel.predownloadPersonalizedDDI()
                            } label: {
                                Text(L10n.tr("settings.ddi.predownload"))
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.borderless)
                            .foregroundStyle(RelocTheme.accent)
                        }
                    }

                    Button {
                        RelocTheme.hapticLight()
                        RelocDocumentPicker.present(kind: .ddiComponent) { url in
                            if viewModel.importDDIFileFromUI(url) {
                                RelocTheme.hapticSuccess()
                            }
                        }
                    } label: {
                        Text(L10n.tr("settings.ddi.import_offline"))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(RelocTheme.accent)
                    }
                    .buttonStyle(.borderless)
                    .disabled(viewModel.isDownloadingDDI)
                }
            }

            // MFi-v3 Credential Status & Optional Override (used by CarKit Loopback & Virtual Accessory)
            if viewModel.injectionTransportMode != .developerSimulation {
                HStack(spacing: 10) {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L10n.tr("settings.mfi.title"))
                            Text(
                                viewModel.isMFiAvailable
                                    ? (viewModel.hasCustomMFiOverride
                                        ? L10n.tr("settings.mfi.custom_ready")
                                        : L10n.tr("settings.mfi.bundled_ready"))
                                    : L10n.tr("settings.mfi.missing_hint")
                            )
                            .font(.caption)
                            .foregroundStyle(viewModel.isMFiAvailable ? RelocTheme.emerald : RelocTheme.amber)
                        }
                    } icon: {
                        SettingsIconBadge(
                            systemName: "key.radiowaves.forward.fill",
                            color: viewModel.isMFiAvailable ? RelocTheme.emerald : RelocTheme.amber
                        )
                    }
                    Spacer()
                    Button {
                        RelocTheme.hapticLight()
                        RelocDocumentPicker.present(kind: .mfiCredential) { url in
                            if viewModel.importMFiCredentialFileFromUI(url) {
                                RelocTheme.hapticSuccess()
                            }
                        }
                    } label: {
                        Text(L10n.tr("settings.mfi.import_button"))
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(RelocTheme.accent)
                    .disabled(viewModel.snapshot.isRunning)

                    if viewModel.hasCustomMFiOverride && !viewModel.snapshot.isRunning {
                        Button(role: .destructive) {
                            RelocTheme.hapticLight()
                            viewModel.resetCustomMFiCredentials()
                        } label: {
                            Image(systemName: "arrow.counterclockwise")
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
        } header: {
            Text(L10n.tr("settings.section.transport"))
        } footer: {
            Text(L10n.tr("settings.transport.footer"))
        }
    }

    private var activePairingCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                if pairing.isRunning {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(RelocTheme.crimson)
                }
                Text(pairing.status)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(pairing.error != nil ? RelocTheme.crimson : .primary)
                Spacer()
            }

            if let pin = pairing.pin, !pin.isEmpty {
                HStack(spacing: 12) {
                    Text(pin)
                        .font(.system(size: 28, weight: .bold, design: .monospaced))
                        .tracking(3)
                        .foregroundStyle(RelocTheme.accent)
                        .environment(\.layoutDirection, .leftToRight)
                    Spacer()
                    Button {
                        UIPasteboard.general.string = pin
                        RelocTheme.hapticLight()
                        copiedPinCode = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            copiedPinCode = false
                        }
                    } label: {
                        Text(copiedPinCode ? L10n.tr("settings.shortcuts.copied") : L10n.tr("pairing.action.copy_pin"))
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(RelocTheme.accent.opacity(0.14), in: Capsule())
                            .foregroundStyle(RelocTheme.accent)
                    }
                    .buttonStyle(.borderless)
                }
                .padding(10)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            if pairing.isRunning {
                HStack(spacing: 10) {
                    Button {
                        RelocTheme.hapticLight()
                        pairing.toggleFloatingGuide()
                    } label: {
                        Label(L10n.tr("pairing.action.toggle_pip"), systemImage: "pip")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(RelocTheme.accent)

                    Spacer()

                    Button(role: .destructive) {
                        RelocTheme.hapticLight()
                        pairing.cancel(reason: L10n.tr("pairing.status.cancelled"))
                    } label: {
                        Text(L10n.tr("common.cancel"))
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
        .padding(.vertical, 4)
    }
}
