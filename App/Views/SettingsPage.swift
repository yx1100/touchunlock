import AppKit
import DurianCore
import SwiftUI

struct SettingsPage: View {
    let model: AppModel
    @State private var confirmForget = false
    @State private var showLockPasswordSheet = false
    /// 配对指引默认折叠。
    @State private var showPairingHelp = false

    var body: some View {
        Form {
            Section {
                Label("On the lock screen, any enrolled finger unlocks this Mac while this app is running.", systemImage: "lock.open.fill")
                    .foregroundStyle(.secondary)
                Label("On the desktop, touching a finger types that finger's assigned password into the active password field, or runs its shortcut.", systemImage: "touchid")
                    .foregroundStyle(.secondary)
            } header: {
                Text("How It Works")
            }

            Section {
                LabeledContent {
                    Button("Set…") { showLockPasswordSheet = true }
                        .disabled(!model.isReady || model.isSavingLockScreenPassword)
                } label: {
                    Label("Lock Screen Password", systemImage: "key.fill")
                }
            } header: {
                Text("Lock Screen")
            } footer: {
                Text("Sent directly to the device so any enrolled finger can unlock the lock screen. Not stored in this Mac's keychain. Only needed on first setup or when your Mac login password changes.")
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
                Toggle(isOn: Binding(get: { model.showMenuBarIcon }, set: model.setShowMenuBarIcon)) {
                    Label("Show in Menu Bar", systemImage: "menubar.rectangle")
                }
            } header: {
                Text("General")
            } footer: {
                Text("When the menu bar icon is hidden, open TouchUnlock again to show the window.")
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
                privacyRow("key.fill", "Each fingerprint's password stays in this Mac's keychain and is never sent over Bluetooth. The lock screen password is written only to the device.")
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
        .sheet(isPresented: $showLockPasswordSheet) {
            LockScreenPasswordSheet(model: model)
        }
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

/// 将 Mac 登录密码一次性写入设备（用于锁屏解锁），不在本机钥匙串留副本。
private struct LockScreenPasswordSheet: View {
    let model: AppModel

    @Environment(\.dismiss) private var dismiss
    @State private var input = ""
    @State private var reveal = false

    private var invalid: Bool { !input.isEmpty && !PasswordPolicy.isValid(input) }
    private var canSave: Bool { !input.isEmpty && !invalid && model.isReady && !model.isSavingLockScreenPassword }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Lock Screen Password", systemImage: "key.fill")
                .font(.headline)
            Text("Enter your Mac login password to write it to the device. Any enrolled finger will use it on the lock screen. This Mac does not keep a copy.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Group {
                if reveal {
                    TextField("Mac login password", text: $input)
                } else {
                    SecureField("Mac login password", text: $input)
                }
            }
            .textFieldStyle(.roundedBorder)
            .textContentType(.password)
            .onSubmit(save)

            Toggle("Show Password", isOn: $reveal)

            if invalid {
                Text("Use printable ASCII only, up to \(PasswordPolicy.maxLength) characters.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save to Device", action: save)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
        }
        .padding(22)
        .frame(width: 430)
    }

    private func save() {
        guard canSave else { return }
        model.updateLockScreenPassword(input)
        input = ""
        reveal = false
        dismiss()
    }
}
