import AppKit
import DurianCore
import SwiftUI

struct SettingsPage: View {
    let model: AppModel
    @State private var confirmForget = false
    /// 配对指引默认折叠。
    @State private var showPairingHelp = false

    var body: some View {
        Form {
            Section {
                Label("The device types the password only while this app is running.", systemImage: "checkmark.shield.fill")
                    .foregroundStyle(.secondary)
            } header: {
                Text("How It Works")
            }

            Section {
                LabeledContent {
                    if model.hasAccessibilityPermission {
                        Label("Allowed", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    } else {
                        Button("Allow…") { model.requestAccessibilityPermission() }
                    }
                } label: {
                    Label("Device Control and Data Access", systemImage: "lock.shield")
                }
                if !model.hasAccessibilityPermission {
                    LabeledContent {
                        Button("Open System Settings…") { model.openAccessibilitySettings() }
                    } label: {
                        Text("Already denied once?")
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Permissions")
            } footer: {
                Text("Lets the app find the active password field and type your password or shortcut when you touch the sensor.")
            }

            Section {
                Toggle(isOn: Binding(get: { model.showHUD }, set: { model.showHUD = $0 })) {
                    Label("Show On-Screen Notifications", systemImage: "bell.badge")
                }
            } header: {
                Text("Feedback")
            } footer: {
                Text("Shows a brief panel after you touch the sensor. The reader blinks green on success and red if the password could not be entered or the finger is unknown.")
            }

            Section {
                Toggle(isOn: Binding(get: { model.launchAtLogin }, set: model.setLaunchAtLogin)) {
                    Label("Open at Login", systemImage: "power")
                }
                Toggle(isOn: Binding(get: { model.showDockIcon }, set: model.setShowDockIcon)) {
                    Label("Show in Dock", systemImage: "dock.rectangle")
                }
            } header: {
                Text("General")
            } footer: {
                Text("When the Dock icon is hidden, the app stays in the menu bar.")
            }

            Section {
                LabeledContent {
                    Button("Open…") { model.openBluetoothSettings() }
                } label: {
                    Label("Bluetooth Settings", systemImage: "wave.3.right")
                }
                LabeledContent {
                    Button("Search Again") { confirmForget = true }
                } label: {
                    Label("Search for the Device Again", systemImage: "arrow.clockwise")
                }
            } header: {
                Text("Device")
            } footer: {
                Text("Use this when the app cannot find the device, for example after pairing it again in Bluetooth settings. Nothing on the device is erased.")
            }

            Section {
                LabeledContent {
                    Button("Pair") { model.pairDevice() }
                        .disabled(!model.isReady)
                } label: {
                    Label("Pair with This Mac", systemImage: "link")
                }
            } header: {
                Text("Advanced")
            } footer: {
                Text("Needed only when the reader has to learn this Mac again, for example after it was forgotten in Bluetooth settings.")
            }

            Section(isExpanded: $showPairingHelp) {
                pairingStep(1, "Press and hold the button on the reader for 3 seconds.")
                pairingStep(2, "The light blinks quickly to confirm pairing mode.")
                pairingStep(3, "Pairing mode lasts about a minute; a short press ends it early.")
                Label("Pairing replaces the device this reader was bound to before.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .listRowBackground(Color.orange.opacity(0.10))
            } header: {
                Label("Enter Pairing Mode", systemImage: "light.beacon.max")
            }

            Section {
                privacyRow("wifi.slash", "No network access. The app contains no networking code.")
                privacyRow("lock.shield", "Uses Bluetooth to connect to the reader and Device Control and Data Access only when you touch the sensor.")
                privacyRow("key.fill", "The password copy stays in this Mac's keychain.")
                privacyRow("text.alignleft", "The log never contains passwords.")
            } header: {
                Text("Privacy")
            }

            Section {
                LabeledContent("Version", value: Bundle.main.appVersion)
            } header: {
                Text("About")
            }
        }
        .formStyle(.grouped)
        .onAppear { model.refreshSystemPermissions() }
        .confirmationDialog("Search for the device again?", isPresented: $confirmForget, titleVisibility: .visible) {
            Button("Search Again") { model.forgetDevice() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The app restarts its search. Nothing on the device is erased.")
        }
    }

    private func privacyRow(_ symbol: String, _ text: LocalizedStringKey) -> some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: symbol).foregroundStyle(.green)
        }
    }

    private func pairingStep(_ index: Int, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(verbatim: "\(index)")
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 20, height: 20)
                .background(Circle().fill(Color.secondary.opacity(0.14)))
            Text(text)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
    }
}
