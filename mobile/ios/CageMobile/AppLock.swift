import Foundation
import LocalAuthentication
import SwiftUI
import UIKit

enum LockInterval: Int, CaseIterable, Identifiable {
    case immediately = 0, oneMinute = 60, fiveMinutes = 300, fifteenMinutes = 900, oneHour = 3600
    var id: Int {rawValue}
    var title: LocalizedStringKey {
        switch self {
        case .immediately: return "立即"
        case .oneMinute: return "1 分钟"
        case .fiveMinutes: return "5 分钟"
        case .fifteenMinutes: return "15 分钟"
        case .oneHour: return "1 小时"
        }
    }
}

/// What the device will actually use for `.deviceOwnerAuthentication`.
enum LockMethod {
    case faceID, touchID, opticID, passcode
    static var current: LockMethod {
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) else {return .passcode}
        switch context.biometryType {
        case .faceID: return .faceID
        case .touchID: return .touchID
        case .opticID: return .opticID
        default: return .passcode
        }
    }
    var lockTitle: LocalizedStringKey {
        switch self {
        case .faceID: return "面容 ID 锁"
        case .touchID: return "触控 ID 锁"
        case .opticID: return "Optic ID 锁"
        case .passcode: return "设备密码锁"
        }
    }
    var symbol: String {
        switch self {
        case .faceID: return "faceid"
        case .touchID: return "touchid"
        case .opticID: return "opticid"
        case .passcode: return "lock"
        }
    }
}

/// App lock. Shown in its own UIWindow above everything (sheets and alerts included);
/// it never touches the connections, which ConnectionModel suspends/resumes on its own.
final class AppLock: ObservableObject {
    static let shared = AppLock()
    static let enabledKey = "app-lock-enabled"
    static let intervalKey = "app-lock-interval"

    @Published private(set) var locked = false
    @Published private(set) var message: String?
    private var covered = false
    private var forced = false
    private var installed = false
    private var prompted = false
    private var authenticating = false
    private var backgroundedAt: UInt64?
    private weak var scene: UIWindowScene?
    private var window: UIWindow?

    var enabled: Bool {forced || UserDefaults.standard.bool(forKey: Self.enabledKey)}
    private var interval: UInt64 {
        UInt64(max(0, UserDefaults.standard.object(forKey: Self.intervalKey) as? Int ?? LockInterval.oneMinute.rawValue))
    }
    /// Monotonic and keeps counting while the device sleeps; in memory only.
    private static func now() -> UInt64 {clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)}

    func install() {
        guard !installed else {return}
        installed = true
        #if targetEnvironment(simulator)
        // Screenshot hook: CAGE_TEST_ARGS="-locked" forces the lock on for this launch.
        if (ProcessInfo.processInfo.environment["CAGE_TEST_ARGS"] ?? "").split(separator: " ").contains("-locked") {forced = true}
        #endif
        ShareStore.lockEnabled = enabled
        let center = NotificationCenter.default
        center.addObserver(forName: UIScene.willConnectNotification, object: nil, queue: .main) {[weak self] note in
            self?.connect(note.object as? UIWindowScene)
        }
        center.addObserver(forName: UIScene.willDeactivateNotification, object: nil, queue: .main) {[weak self] _ in
            self?.deactivate()
        }
        center.addObserver(forName: UIScene.didEnterBackgroundNotification, object: nil, queue: .main) {[weak self] _ in
            self?.background()
        }
        center.addObserver(forName: UIScene.willEnterForegroundNotification, object: nil, queue: .main) {[weak self] _ in
            self?.foreground()
        }
        center.addObserver(forName: UIScene.didActivateNotification, object: nil, queue: .main) {[weak self] note in
            // Fallback in case the scene connected before install().
            self?.connect(note.object as? UIWindowScene)
            self?.activate()
        }
    }

    // MARK: Scene lifecycle

    private func connect(_ scene: UIWindowScene?) {
        guard let scene, self.scene == nil else {return}
        self.scene = scene
        if enabled {engage()} // Cold start always locks.
    }
    private func deactivate() {
        // The system auth sheet deactivates the scene; don't cover Settings while enabling.
        guard enabled, locked || !authenticating else {return}
        covered = true; update()
    }
    private func background() {
        guard enabled else {return}
        covered = true
        if !locked {backgroundedAt = Self.now()}
        update()
    }
    private func foreground() {
        defer {backgroundedAt = nil}
        guard enabled else {return}
        if locked {prompted = false}
        else if let since = backgroundedAt, Self.now() &- since >= interval * NSEC_PER_SEC {engage()}
    }
    private func activate() {
        covered = false; update()
        if locked, !prompted {prompted = true; unlock()}
    }

    private func engage() {
        locked = true; prompted = false; message = nil
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        update()
    }

    private func update() {
        let shown = locked || covered
        // Keep VoiceOver from reaching the app underneath the cover.
        for other in scene?.windows ?? [] where other !== window {other.accessibilityElementsHidden = shown}
        guard shown else {window?.isHidden = true; return}
        // The keyboard lives in its own window above the cover; close it so typed text isn't left on screen.
        for other in scene?.windows ?? [] where other !== window {other.endEditing(true)}
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        if window == nil, let scene = scene ?? UIApplication.shared.connectedScenes.compactMap({$0 as? UIWindowScene}).first {
            let window = UIWindow(windowScene: scene)
            window.windowLevel = .alert + 1
            let host = UIHostingController(rootView: AppLockView(lock: self))
            host.view.accessibilityViewIsModal = true
            window.rootViewController = host
            self.window = window
        }
        window?.isHidden = false
        window?.layoutIfNeeded()
    }

    // MARK: Authentication

    func unlock() {
        guard locked, !authenticating else {return}
        message = nil
        authenticate(reason: String(localized: "解锁 Cage")) {[weak self] success, error in
            guard let self else {return}
            if success {
                self.locked = false; self.update()
                ShareInbox.shared.process()
            } else if let error = error as? LAError, error.code == .passcodeNotSet, !self.forced {
                // No device passcode left: the lock can't be satisfied, so don't strand the user.
                self.locked = false; self.update()
                ShareInbox.shared.process()
            } else {
                self.message = self.forced ? nil : Self.describe(error)
            }
        }
    }

    func authenticate(reason: String, completion: @escaping (Bool, Error?) -> Void) {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {completion(false, error); return}
        authenticating = true
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) {success, error in
            DispatchQueue.main.async {
                self.authenticating = false
                completion(success, error)
            }
        }
    }

    /// nil for user/system cancellations, which need no message.
    static func describe(_ error: Error?) -> String? {
        guard let error else {return nil}
        if let error = error as? LAError {
            switch error.code {
            case .userCancel, .systemCancel, .appCancel: return nil
            case .passcodeNotSet: return String(localized: "请先在系统设置中设置设备密码。")
            default: break
            }
        }
        return error.localizedDescription
    }
}

struct AppLockView: View {
    @ObservedObject var lock: AppLock
    @AppStorage("appearance-theme") private var theme = CageTheme.system
    private let method = LockMethod.current

    var body: some View {
        ZStack {
            CageStyle.paper.ignoresSafeArea()
            VStack(spacing: 28) {
                Image("CageMark").resizable().scaledToFit().frame(width: 120, height: 120)
                    .clipShape(RoundedRectangle(cornerRadius: 16)).accessibilityHidden(true)
                if lock.locked {
                    Text("Cage 已锁定").font(.title2.bold())
                    Button {lock.unlock()} label: {
                        ActionLabel(title: "解锁", symbol: method.symbol, height: 56)
                    }.buttonStyle(CageButtonStyle()).frame(maxWidth: 276)
                    if let message = lock.message {
                        Text(message).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                }
            }.padding(24)
        }.tint(CageStyle.ink).preferredColorScheme(theme.scheme)
    }
}

/// Settings section; the toggle only turns on after one successful authentication.
struct AppLockSection: View {
    @AppStorage(AppLock.enabledKey) private var enabled = false
    @AppStorage(AppLock.intervalKey) private var interval = LockInterval.oneMinute.rawValue
    @State private var failure: String?
    @State private var method = LockMethod.current

    var body: some View {
        Section {
            Toggle(isOn: Binding(get: {enabled}, set: {on in
                failure = nil
                guard on else {enabled = false; return}
                AppLock.shared.authenticate(reason: String(localized: "验证身份以开启应用锁")) {success, error in
                    if success {enabled = true} else {failure = AppLock.describe(error)}
                }
            })) {
                Label(method.lockTitle, systemImage: method.symbol)
            }.tint(.green)
            .onChange(of: enabled) {_, value in ShareStore.lockEnabled = value}
            Picker("锁定间隔", selection: $interval) {
                ForEach(LockInterval.allCases) {option in Text(option.title).tag(option.rawValue)}
            }.disabled(!enabled)
            if let failure {Text(failure).font(.footnote).foregroundStyle(.secondary)}
        } header: {
            Text("安全")
        } footer: {
            Text("开启后，启动 Cage 或离开超过锁定间隔时需要验证身份。")
        }
    }
}
