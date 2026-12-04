import SwiftUI
import LocalAuthentication
import Security

/// Who am I? Used to mark this phone in the device list (you can't usefully control yourself).
enum DeviceIdentity {
    static var wifiAddress: String? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return nil }
        defer { freeifaddrs(first) }
        for item in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let interface = item.pointee
            guard String(cString: interface.ifa_name) == "en0", let addr = interface.ifa_addr,
                  Int32(addr.pointee.sa_family) == AF_INET else { continue }
            var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0 {
                return String(cString: buf)
            }
        }
        return nil
    }

    static let productType: String = {
        var u = utsname()
        uname(&u)
        return withUnsafeBytes(of: &u.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }()
}

/// Remote iPhones' lock-screen passcodes, stored only on this phone, in the Keychain, behind Face ID.
enum PasscodeVault {
    private static let service = "magicontrol.passcode"
    private static func flagKey(_ id: String) -> String { "hasPasscode." + id }

    static func has(_ id: String) -> Bool { UserDefaults.standard.bool(forKey: flagKey(id)) }

    @discardableResult
    static func save(_ code: String, for id: String) -> Bool {
        delete(id)
        guard let ac = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly,
                                                       .biometryCurrentSet, nil) else { return false }
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id,
            kSecValueData as String: Data(code.utf8),
            kSecAttrAccessControl as String: ac,
        ]
        let ok = SecItemAdd(q as CFDictionary, nil) == errSecSuccess
        UserDefaults.standard.set(ok, forKey: flagKey(id))
        return ok
    }

    /// Prompts for Face ID, then returns the stored code.
    static func load(_ id: String, reason: String) async -> String? {
        let ctx = LAContext()
        guard (try? await ctx.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: reason)) == true else {
            return nil
        }
        return await Task.detached {
            let q: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: id,
                kSecReturnData as String: true,
                kSecUseAuthenticationContext as String: ctx,
            ]
            var out: CFTypeRef?
            guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
            return String(data: d, encoding: .utf8)
        }.value
    }

    static func delete(_ id: String) {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: id]
        SecItemDelete(q as CFDictionary)
        UserDefaults.standard.set(false, forKey: flagKey(id))
    }
}

/// Unlock a remote iPhone. Its passcode keypad can't be seen in the stream (iOS blanks secure UI
/// from screen capture), so the code is entered here and typed on the remote in one go.
struct UnlockSheet: View {
    let target: TargetInfo
    /// (code, remember): when remembered, the Mac also keeps it and unlocks this phone by itself.
    var send: (String, Bool) -> Void
    var forget: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var remember = true
    @State private var saved = false
    @State private var error: String?
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            Form {
                if saved {
                    Section {
                        Button {
                            Task {
                                if let c = await PasscodeVault.load(target.id, reason: "解锁 \(target.name)") {
                                    send(c, true); dismiss()
                                } else {
                                    error = "面容 ID 验证未通过"
                                }
                            }
                        } label: {
                            Label("用面容 ID 解锁", systemImage: "faceid").font(.headline)
                        }
                        Button("忘记已保存的密码", role: .destructive) {
                            PasscodeVault.delete(target.id); forget(); saved = false; focused = true
                        }
                    } footer: {
                        Text("密码保存在这台手机和你的 Mac 的钥匙串里。手机自己锁屏后，只要有人打开它，Mac 会自动解锁，不用再输。")
                    }
                } else {
                    Section {
                        SecureField("\(target.name) 的锁屏密码", text: $code)
                            .keyboardType(.numbersAndPunctuation)
                            .textContentType(.oneTimeCode)
                            .focused($focused)
                            .onSubmit(unlock)
                        Toggle("记住密码，以后自动解锁", isOn: $remember)
                        Button("解锁", action: unlock).disabled(code.isEmpty)
                    } footer: {
                        Text(target.isAndroid
                             ? "在这里输入后，会自动点亮屏幕、调出密码界面并输入。也可以直接在画面上点数字解锁。"
                             : "iOS 出于安全会在截屏/录屏里隐藏锁屏密码键盘，所以远端画面上看不到键盘。在这里输入后，会自动唤醒、上滑并输入密码。")
                    }
                }
                if let error {
                    Text(error).foregroundStyle(.red).font(.footnote)
                }
            }
            .navigationTitle("解锁 \(target.name)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
            .onAppear {
                saved = PasscodeVault.has(target.id)
                if !saved { focused = true }
            }
            .onDisappear { code = "" }
        }
        .preferredColorScheme(.dark)
    }

    private func unlock() {
        guard !code.isEmpty else { return }
        if remember { PasscodeVault.save(code, for: target.id) }
        send(code, remember)
        code = ""
        dismiss()
    }
}
