import DurianCore
import SwiftUI

struct FingerprintsPage: View {
    let model: AppModel

    @State private var pendingDelete: Int?
    /// 正在编辑的指纹（改密码、改名或改快捷键）。三件事共用一个 sheet，
    /// 免得同一个视图上挂多个 `.sheet(item:)`。
    @State private var editing: EditTarget?

    private enum EditTarget: Identifiable {
        case password(Int)
        case rename(Int)
        case shortcut(Int)

        var id: String {
            switch self {
            case .password(let id): return "password-\(id)"
            case .rename(let id): return "rename-\(id)"
            case .shortcut(let id): return "shortcut-\(id)"
            }
        }
    }

    private var ids: [Int] { model.fingerprints?.registeredIds ?? [] }

    private var blocker: LocalizedStringKey? {
        if !model.isReady { return "Connect the device to manage fingerprints." }
        return nil
    }

    var body: some View {
        Form {
            Section {
                if ids.isEmpty {
                    ContentUnavailableView {
                        Label("No Fingerprints", systemImage: "touchid")
                    } description: {
                        Text(model.isReady ? "Add a fingerprint to unlock with a touch." : "Connect the device to see its fingerprints.")
                    }
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                } else {
                    ForEach(ids, id: \.self) { id in
                        FingerprintRow(
                            id: id,
                            name: model.displayName(for: id),
                            canEdit: model.isReady,
                            hasPassword: model.hasPassword(for: id),
                            shortcut: model.shortcut(for: id),
                            flashing: model.flashingFingerprint == id,
                            editPassword: { editing = .password(id) },
                            editShortcut: { editing = .shortcut(id) },
                            rename: { editing = .rename(id) },
                            delete: { pendingDelete = id })
                    }
                }
            } header: {
                if let max = model.fingerprints?.maxFingerprint, !ids.isEmpty {
                    Text("Enrolled · \(ids.count) of \(max)")
                }
            }

            Section {
                HStack {
                    Button {
                        model.startEnroll()
                    } label: {
                        Label("Add Fingerprint", systemImage: "plus.circle.fill")
                    }
                    .disabled(blocker != nil || model.enroll.isBusy)

                    Spacer()

                    // 只有一个测试入口：测「任意已录入的手指」，由面板给出结果。
                    // 一枚指纹都没录入时没有可测的对象，禁用并说明原因，
                    // 否则点下去只能等到识别超时。
                    Button {
                        model.startFingerprintTest()
                    } label: {
                        Label("Test", systemImage: "hand.point.up.left")
                    }
                    .disabled(blocker != nil || model.enroll.isBusy
                              || model.fingerprintTest != nil || ids.isEmpty)
                    .help(ids.isEmpty ? "Add a fingerprint first." : "Test the reader")
                }
            } footer: {
                if let blocker {
                    Text(blocker)
                }
            }
        }
        .formStyle(.grouped)
        .sheet(item: $editing) { target in
            switch target {
            case .password(let id):
                FingerprintPasswordSheet(model: model, id: id)
            case .rename(let id):
                FingerprintRenameSheet(model: model, id: id)
            case .shortcut(let id):
                FingerprintShortcutSheet(model: model, id: id)
            }
        }
        .alert("Delete this fingerprint?", isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        )) {
            Button("Delete", role: .destructive) {
                if let id = pendingDelete { model.deleteFingerprint(id) }
                pendingDelete = nil
            }
            Button("Cancel", role: .cancel) { pendingDelete = nil }
        } message: {
            Text("This cannot be undone.")
        }
    }
}

private struct FingerprintRow: View {
    let id: Int
    let name: String
    let canEdit: Bool
    let hasPassword: Bool
    /// 已绑定的快捷键；nil 表示没有。
    let shortcut: Shortcut?
    /// 刚被识别到，行背景闪几下。
    let flashing: Bool
    let editPassword: () -> Void
    let editShortcut: () -> Void
    let rename: () -> Void
    let delete: () -> Void

    @State private var pulse = false

    var body: some View {
        HStack(spacing: 12) {
            IconBadge(systemName: "touchid", color: .pink, size: 28,
                      scale: 0.90, nudge: CGSize(width: -0.0043, height: 0.0043))
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(name)
                    Button(action: rename) {
                        Image(systemName: "pencil")
                    }
                    .buttonStyle(.borderless)
                    .help("Rename")
                    .disabled(!canEdit)
                }
                HStack(spacing: 6) {
                    passwordStatus
                    Text(verbatim: "·")
                    shortcutStatus
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Password…", action: editPassword)
            Button("Shortcut…", action: editShortcut)
            Button(role: .destructive, action: delete) {
                Image(systemName: "trash")
            }
            .help("Delete")
            .disabled(!canEdit)
        }
        .padding(.vertical, 2)
        .background {
            // 识别到这一枚时整行闪几下；用中性灰而不是强调色，避免和「选中」混淆。
            // repeatForever 在 flashing 变回 false 时才停下，所以这里不做「闪几次」的计数，
            // 靠模型那边 2.4 秒后清标志。
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.secondary.opacity(pulse ? 0.22 : 0))
                .padding(.horizontal, -6)
                .padding(.vertical, -3)
        }
        .onChange(of: flashing, initial: true) { _, on in
            if on {
                withAnimation(.easeInOut(duration: 0.28).repeatForever(autoreverses: true)) {
                    pulse = true
                }
            } else {
                withAnimation(.easeOut(duration: 0.18)) { pulse = false }
            }
        }
    }

    @ViewBuilder private var passwordStatus: some View {
        if hasPassword {
            Text("Password assigned")
        } else {
            Text("No password")
                .foregroundStyle(.tertiary)
        }
    }

    /// 快捷键状态：绑定了就画成一排键帽，没绑定用更淡的文字，扫一眼就能分出来。
    @ViewBuilder private var shortcutStatus: some View {
        if let shortcut {
            HStack(spacing: 3) {
                Image(systemName: "keyboard")
                KeyCaps(keys: shortcut.keys)
            }
            .help("Shortcut: \(shortcut.display)")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Shortcut: \(shortcut.display)")
        } else {
            Text("No shortcut")
                .foregroundStyle(.tertiary)
        }
    }
}

/// 一排小键帽，用来显示快捷键，例如 ⌃ ⌥ K。
private struct KeyCaps: View {
    let keys: [String]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(keys.enumerated()), id: \.offset) { _, key in
                Text(verbatim: key)
                    .font(.caption.weight(.medium).monospaced())
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 4)
                    .frame(minWidth: 16, minHeight: 16)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(Color.primary.opacity(0.07))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.18), lineWidth: 0.5)
                    )
            }
        }
    }
}

/// 给指纹改名。名字只存在这台 Mac 上，设备那边仍然只有编号。
private struct FingerprintRenameSheet: View {
    let model: AppModel
    let id: Int

    @Environment(\.dismiss) private var dismiss
    @State private var input = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Rename Fingerprint \(id)", systemImage: "pencil")
                .font(.headline)
            Text("The name is kept on this Mac only. Fingerprints are stored by number on the device.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            TextField("Name", text: $input)
                .textFieldStyle(.roundedBorder)
                .onSubmit(save)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save", action: save)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 400)
        .onAppear { input = model.fingerprintNames[String(id)] ?? "" }
    }

    private func save() {
        model.rename(id, to: input)
        dismiss()
    }
}

/// 给某枚指纹绑定快捷键：没有窗口在等密码时按这枚指纹，就发出这组按键。
private struct FingerprintShortcutSheet: View {
    let model: AppModel
    let id: Int

    @Environment(\.dismiss) private var dismiss
    @State private var shortcut: Shortcut?
    @State private var recording = false
    @State private var monitor: Any?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(model.displayName(for: id), systemImage: "touchid")
                .font(.headline)
            Text("Presses this shortcut when the finger is recognized and no window is asking for a password.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Button(action: toggleRecording) {
                Group {
                    if recording { Text("Press a shortcut…") }
                    else if let shortcut { Text(verbatim: shortcut.display) }
                    else { Text("Click to Record") }
                }
                .frame(maxWidth: .infinity)
            }
            .controlSize(.large)

            HStack {
                if shortcut != nil {
                    Button("Clear") { shortcut = nil }
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    model.setShortcut(shortcut, for: id)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 400)
        .onAppear { shortcut = model.shortcut(for: id) }
        .onDisappear(perform: stopRecording)
    }

    private func toggleRecording() {
        if recording { stopRecording(); return }
        recording = true
        // 录制期间吞掉所有按键，免得触发 sheet 自己的 Esc/回车快捷键。
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode != 53 { shortcut = Shortcut(event: event) }
            stopRecording()
            return nil
        }
    }

    private func stopRecording() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        recording = false
    }
}

/// 给某枚指纹绑定独立密码。仅存本机钥匙串，只在未锁屏且检测到密码框时输入；
/// 锁屏解锁与该绑定无关。
struct FingerprintPasswordSheet: View {
    let model: AppModel
    let id: Int
    var onDone: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var input = ""
    @State private var reveal = false

    private var invalid: Bool { !input.isEmpty && !PasswordPolicy.isValid(input) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(model.displayName(for: id), systemImage: "touchid")
                .font(.headline)
            Text("Types this password into the active password field when you touch this finger. Stored only in this Mac's keychain and does not affect lock screen unlock.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Group {
                if reveal {
                    TextField("Password", text: $input)
                } else {
                    SecureField("Password", text: $input)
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
                if model.hasPassword(for: id) {
                    Button("Remove Password", role: .destructive) {
                        model.removePassword(for: id)
                        close()
                    }
                }
                Spacer()
                Button("Cancel") { close() }
                    .keyboardShortcut(.cancelAction)
                Button("Save", action: save)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(input.isEmpty || invalid)
            }
        }
        .padding(22)
        .frame(width: 430)
    }

    private func save() {
        guard !input.isEmpty, !invalid else { return }
        model.setPassword(input, for: id)
        input = ""
        reveal = false
        close()
    }

    private func close() {
        if let onDone { onDone() } else { dismiss() }
    }
}

// MARK: - 录入弹窗

struct EnrollSheet: View {
    let model: AppModel
    @State private var bindingPasswordID: Int?

    var body: some View {
        if let id = bindingPasswordID {
            FingerprintPasswordSheet(model: model, id: id) {
                bindingPasswordID = nil
                model.closeEnroll()
            }
        } else {
            VStack(spacing: 18) {
                content
            }
            .padding(28)
            .frame(width: 380)
            .interactiveDismissDisabled(model.enroll.isBusy)
        }
    }

    @ViewBuilder private var content: some View {
        switch model.enroll {
        case .idle:
            EmptyView()

        case .starting(let id):
            glyph("touchid", .accentColor, pulsing: true)
            titles(String(localized: "Enrolling Fingerprint \(id)"),
                   String(localized: "Place a finger on the sensor, lift it, then place it again."))
            dots(done: 0, total: model.fingerprints?.enrollTotalSteps ?? 6)
            Button("Cancel") { model.cancelEnroll() }.keyboardShortcut(.cancelAction)

        case .progress(let id, let step, let total):
            glyph("touchid", .accentColor, pulsing: true)
            titles(String(localized: "Enrolling Fingerprint \(id)"),
                   String(localized: "Step \(step) of \(total). Lift your finger, then place it again."))
            dots(done: step, total: total)
            Button("Cancel") { model.cancelEnroll() }.keyboardShortcut(.cancelAction)

        case .done(let id):
            glyph("checkmark.circle.fill", .green)
            titles(String(localized: "Fingerprint \(id) Enrolled"),
                   String(localized: "This finger can unlock the lock screen right away. You can also assign a password for desktop password fields."))
            HStack {
                Button("Done") { model.closeEnroll() }
                    .keyboardShortcut(.cancelAction)
                Button("Set Password…") { bindingPasswordID = id }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }

        case .failed(let message):
            glyph("exclamationmark.triangle.fill", .orange)
            titles(String(localized: "Enrollment Did Not Finish"), message)
            HStack {
                Button("Close") { model.closeEnroll() }.keyboardShortcut(.cancelAction)
                Button("Try Again") {
                    model.closeEnroll()
                    model.startEnroll()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func glyph(_ name: String, _ color: Color, pulsing: Bool = false) -> some View {
        StatusGlyph(systemName: name, color: color, size: 64, pulsing: pulsing)
    }

    private func titles(_ title: String, _ subtitle: String) -> some View {
        VStack(spacing: 4) {
            Text(title).font(.headline)
            Text(subtitle)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func dots(done: Int, total: Int) -> some View {
        HStack(spacing: 8) {
            ForEach(0..<max(total, 1), id: \.self) { index in
                Circle()
                    .fill(index < done ? Color.accentColor : Color.secondary.opacity(0.25))
                    .frame(width: 10, height: 10)
                    .animation(.easeOut(duration: 0.2), value: done)
            }
        }
        .accessibilityElement()
        .accessibilityLabel("\(done) of \(total)")
    }
}
