#if canImport(SwiftUI) && !PHONE_FARM_HEADLESS
import SwiftUI
import UniformTypeIdentifiers

/// Main window: an adaptive grid of device cards, so a farm of many phones fits on one screen
/// and the column count follows the window width.
struct DevicesView: View {
    @ObservedObject var manager: DeviceManager
    @ObservedObject var updater: AppUpdater
    @State private var pendingUpdate: AppUpdater.Release?
    @State private var reportsUpdateFailure = false
    @State private var romDevice: AndroidDevice?
    @State private var proxyDevice: AndroidDevice?
    @State private var threadsDevice: AndroidDevice?
    @State private var profileDevice: AndroidDevice?
    @State private var infoDevice: AndroidDevice?
    @State private var showThreadsSettings = false
    @State private var filter: DeviceFilter = .all
    @State private var search = ""

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let adbError = manager.adbError {
                banner("Không đọc được danh sách thiết bị", details: adbError)
            }
            if let storageError = manager.storageError {
                banner("Chưa lưu được dữ liệu", details: storageError)
            }
            if manager.hasLoaded, !manager.scrcpyAvailable {
                banner("Chưa tìm thấy scrcpy", details: "Cài bằng lệnh brew install scrcpy, sau đó bấm Làm mới.")
            }
            content
        }
        .frame(minWidth: 760, minHeight: 420)
        .background(Color(nsColor: .windowBackgroundColor))
        .task {
            while !Task.isCancelled {
                await manager.refresh()
                try? await Task.sleep(for: .seconds(3))
            }
        }
        .task {
            // Check on launch, then every 6 hours while the app stays open.
            while !Task.isCancelled {
                await updater.check()
                // Keep the Threads/Instagram APKs downloaded so new phones can be set up right away.
                _ = try? await manager.prepareBundledApps()
                try? await Task.sleep(for: .seconds(6 * 60 * 60))
            }
        }
        .onChange(of: updater.state) { state in
            guard reportsUpdateFailure, case .failed(let message) = state else { return }
            reportsUpdateFailure = false
            manager.actionError = .init(title: "Chưa cập nhật được", details: message)
        }
        .confirmationDialog(pendingUpdate.map { "Cập nhật lên v\($0.version)?" } ?? "",
                            isPresented: Binding(get: { pendingUpdate != nil }, set: { if !$0 { pendingUpdate = nil } }),
                            presenting: pendingUpdate) { release in
            Button("Tải và cài v\(release.version)") {
                reportsUpdateFailure = true
                Task { await updater.install(release) }
            }
            Button("Xem thay đổi trên GitHub") { NSWorkspace.shared.open(release.pageURL) }
            Button("Để sau", role: .cancel) {}
        } message: { _ in
            Text(updateMessage)
        }
        .alert(item: $manager.actionError) { error in
            Alert(title: Text(error.title), message: Text(error.details), dismissButton: .default(Text("Đóng")))
        }
        .sheet(item: $romDevice) { device in ROMProfilesSheet(device: device, manager: manager) }
        .sheet(item: $proxyDevice) { device in
            ProxySheet(device: device, onActivity: {
                manager.reportActivity(device, progress: DeviceProgress(message: $0))
            }, onSaved: {
                do { try manager.reloadSavedProxies() }
                catch { manager.actionError = .init(title: "Chưa đọc được proxy đã lưu", details: error.localizedDescription) }
            }, phoneProxy: manager.identities[device.id]?.proxy, onApplied: { line in
                Task {
                    await manager.recordProxy(device, line: line)
                    await manager.startTether(device)
                }
            })
        }
        .sheet(item: $threadsDevice) { device in
            ThreadsFeedSheet(device: device) { manager.reportActivity(device, progress: DeviceProgress(message: $0)) }
                .onAppear { manager.manualDevices.insert(device.id) }
                .onDisappear { manager.manualDevices.remove(device.id) }
        }
        .sheet(item: $profileDevice) { device in
            ThreadsFeedSheet(device: device, profileOnly: true) { manager.reportActivity(device, progress: DeviceProgress(message: $0)) }
                .onAppear { manager.manualDevices.insert(device.id) }
                .onDisappear { manager.manualDevices.remove(device.id) }
        }
        .sheet(item: $infoDevice) { device in
            DeviceInfoSheet(device: device, manager: manager)
        }
        .sheet(isPresented: $showThreadsSettings) { ThreadsSettingsSheet() }
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                Image(systemName: "iphone.gen3")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 44, height: 44)
                    .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    Text("Thiết bị Android").font(.title2.weight(.semibold))
                    Text(summary).foregroundStyle(.secondary)
                }

                Spacer()
                Button {
                    showThreadsSettings = true
                } label: {
                    Label("Cấu hình Threads", systemImage: "gearshape")
                }
                Button {
                    Task { await manager.refresh() }
                } label: {
                    Label("Làm mới", systemImage: "arrow.clockwise")
                }
                .disabled(manager.isRefreshing)
                .keyboardShortcut("r", modifiers: .command)
            }

            HStack(spacing: 12) {
                Picker("Lọc thiết bị", selection: $filter) {
                    ForEach(DeviceFilter.allCases) { item in
                        Text("\(item.title) \(count(item))").tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()

                Spacer(minLength: 8)

                bundleControl
                updateControl

                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Tìm theo tên hoặc serial", text: $search)
                        .textFieldStyle(.plain)
                    if !search.isEmpty {
                        Button {
                            search = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Xóa tìm kiếm")
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color(nsColor: .separatorColor)))
                .frame(maxWidth: 260)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
    }

    /// State of the Threads/Instagram APKs on this Mac; click to check R2 again.
    @ViewBuilder
    private var bundleControl: some View {
        switch manager.bundleStatus {
        case .working(let message):
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("APK").font(.callout).foregroundStyle(.secondary)
            }
            .help(message)
            .fixedSize()
        case .ready(let summary):
            Button {
                Task { _ = try? await manager.prepareBundledApps(force: true) }
            } label: {
                Label("APK", systemImage: "checkmark.circle")
            }
            .help("APK đã sẵn sàng để cài: \(summary). Bấm để kiểm tra bản mới trên máy chủ.")
        case .failed(let message):
            Button {
                Task { _ = try? await manager.prepareBundledApps(force: true) }
            } label: {
                Label("APK", systemImage: "exclamationmark.triangle")
            }
            .foregroundStyle(.orange)
            .help("Chưa tải được APK Threads & Instagram: \(message) Bấm để thử lại.")
        case .idle:
            EmptyView()
        }
    }

    /// Running version (or the update button when GitHub has a newer release) plus a button to check again.
    @ViewBuilder
    private var updateControl: some View {
        let version = "v" + updater.currentVersion
        HStack(spacing: 6) {
            switch updater.state {
            case .available(let release):
                Button {
                    pendingUpdate = release
                } label: {
                    Label("Cập nhật v\(release.version)", systemImage: "arrow.down.circle.fill")
                }
                .buttonStyle(.borderedProminent)
                .help("Đang dùng \(version). Bấm để tải và cài bản mới nhất trên GitHub.")
            case .installing(let message):
                ProgressView().controlSize(.small)
                Text(message).font(.callout).foregroundStyle(.secondary)
            case .checking:
                Label(version, systemImage: "checkmark.seal").font(.callout).foregroundStyle(.secondary)
            case .failed(let message):
                Label(version, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .help("Chưa kiểm tra được phiên bản mới: \(message)")
            case .idle, .upToDate:
                Label(version, systemImage: "checkmark.seal")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .help(updater.state == .upToDate ? "Đang dùng bản mới nhất." : "Chưa kiểm tra phiên bản mới.")
            }
            if updater.state == .checking {
                ProgressView().controlSize(.small).frame(width: 28)
            } else if !isInstallingUpdate {
                Button {
                    Task { await updater.check() }
                } label: {
                    Image(systemName: "arrow.triangle.2.circlepath")
                }
                .help("Kiểm tra lại phiên bản mới nhất trên GitHub")
                .accessibilityLabel("Kiểm tra phiên bản mới")
            }
        }
        .fixedSize()
    }

    private var isInstallingUpdate: Bool {
        if case .installing = updater.state { return true }
        return false
    }

    private var updateMessage: String {
        let running = manager.runningThreads.count
        var text = "Phone Farm sẽ tải bản mới nhất từ GitHub, đóng app, thay bản cũ rồi tự mở lại. Bạn cần nhập lại mật khẩu."
        if running > 0 {
            text += " Threads đang chạy trên \(running) máy sẽ bị dừng."
        }
        return text
    }

    private var summary: String {
        if !manager.hasLoaded { return "Đang tìm thiết bị…" }
        if manager.adbError != nil { return "Danh sách chưa được cập nhật" }
        let ready = manager.devices.filter(\.isReady).count
        let running = manager.devices.filter { manager.runningThreads.contains($0.id) }.count
        var parts = ["\(manager.devices.count) thiết bị", "\(ready) sẵn sàng"]
        if running > 0 { parts.append("\(running) đang chạy Threads") }
        parts.append("\(manager.commentsToday.values.reduce(0, +)) bình luận hôm nay")
        return parts.joined(separator: " · ")
    }

    // MARK: Filtering

    private func matches(_ device: AndroidDevice, _ filter: DeviceFilter) -> Bool {
        let running = manager.runningThreads.contains(device.id)
        let hasIssue = manager.activities[device.id]?.hasIssue == true
        switch filter {
        case .all: return true
        case .running: return running
        case .idle: return device.isReady && !running && !hasIssue
        case .attention: return !device.isReady || (hasIssue && !running)
        }
    }

    private func count(_ filter: DeviceFilter) -> Int {
        manager.devices.filter { matches($0, filter) }.count
    }

    private var visibleDevices: [AndroidDevice] {
        let query = search.trimmingCharacters(in: .whitespaces)
        return manager.devices
            .filter { matches($0, filter) }
            .filter {
                query.isEmpty || $0.name.localizedCaseInsensitiveContains(query)
                    || $0.serial.localizedCaseInsensitiveContains(query)
                    || manager.displayName($0).localizedCaseInsensitiveContains(query)
            }
            // Connected phones first, then by the number in the phone's identity file; serial keeps the order stable.
            .sorted { lhs, rhs in
                let left = (lhs.isReady ? 0 : 1, manager.identities[lhs.id]?.number ?? Int.max, lhs.serial)
                let right = (rhs.isReady ? 0 : 1, manager.identities[rhs.id]?.number ?? Int.max, rhs.serial)
                return left < right
            }
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        let devices = visibleDevices
        if manager.devices.isEmpty {
            emptyState
        } else if devices.isEmpty {
            placeholder(icon: "line.3.horizontal.decrease.circle", title: "Không có thiết bị phù hợp",
                        message: "Thử bộ lọc khác hoặc xóa nội dung tìm kiếm.") {
                Button("Xem tất cả thiết bị") {
                    filter = .all
                    search = ""
                }
            }
        } else {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 320), spacing: 14, alignment: .top)],
                          alignment: .leading, spacing: 14) {
                    ForEach(devices) { device in
                        DeviceCard(device: device, manager: manager,
                                   showInfo: { infoDevice = device },
                                   showProxy: {
                                       if manager.romDevices.contains(device.id) { romDevice = device } else { proxyDevice = device }
                                   },
                                   showROMProfiles: { romDevice = device },
                                   openProfile: {
                                       Task { if await manager.openThreads(device) { profileDevice = device } }
                                   },
                                   autoProfile: { Task { await manager.autoUpdateProfile(device) } },
                                   runThreads: { manager.runThreads(device) },
                                   openManual: {
                                       Task { if await manager.openThreads(device) { threadsDevice = device } }
                                   })
                    }
                }
                .padding(20)
            }
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if !manager.hasLoaded {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if manager.adbError == nil {
            placeholder(icon: "cable.connector", title: "Chưa có thiết bị",
                        message: "Kết nối điện thoại bằng USB, bật USB debugging và chấp nhận yêu cầu cấp quyền trên điện thoại.") {
                EmptyView()
            }
        } else {
            Spacer()
        }
    }

    private func placeholder<Actions: View>(icon: String, title: String, message: String,
                                            @ViewBuilder actions: () -> Actions) -> some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 30))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(title).font(.headline)
            Text(message)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
            actions()
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func banner(_ title: String, details: String) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.callout.weight(.semibold))
                Text(details).font(.callout).textSelection(.enabled)
            }
        } icon: {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, 20)
        .padding(.top, 12)
    }
}

enum DeviceFilter: String, CaseIterable, Identifiable {
    case all, running, idle, attention

    var id: Self { self }

    var title: String {
        switch self {
        case .all: return "Tất cả"
        case .running: return "Đang chạy"
        case .idle: return "Sẵn sàng"
        case .attention: return "Cần chú ý"
        }
    }
}

// MARK: - Device card

private struct DeviceCard: View {
    let device: AndroidDevice
    @ObservedObject var manager: DeviceManager
    let showInfo: () -> Void
    let showProxy: () -> Void
    let showROMProfiles: () -> Void
    let openProfile: () -> Void
    let autoProfile: () -> Void
    let runThreads: () -> Void
    let openManual: () -> Void
    @State private var editingIdentity = false
    @State private var nameDraft = ""
    @State private var numberDraft = ""
    @State private var identityError: String?
    @State private var savingIdentity = false
    @State private var copiedLog = false
    @State private var rotationMode: ROMProfileRotation.Mode?

    private var isRunning: Bool { manager.runningThreads.contains(device.id) || manager.stoppingThreads.contains(device.id) }
    private var activity: DeviceManager.Activity? { manager.activities[device.id] }
    private var hasIssue: Bool { activity?.hasIssue == true && !isRunning }
    private var canUse: Bool { device.isReady && manager.adbError == nil && !manager.romChecking.contains(device.id) && !manager.romBusy.contains(device.id) }
    /// Actions on the phone need its proxy; only Proxy, Info and renaming work without it.
    private var canOperate: Bool { canUse && manager.isProxyReady(device) }

    private var tone: (label: String, color: Color) {
        if !device.isReady {
            return (device.statusLabel, device.status == "unauthorized" ? .yellow : .secondary)
        }
        if isRunning { return ("Đang chạy", .accentColor) }
        if hasIssue { return ("Cần chú ý", .orange) }
        return ("Sẵn sàng", .green)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            titleRow
            activityBlock
            if let missing = manager.missingApps[device.id], !missing.isEmpty {
                installAppsButton(missing)
            }
            proxyRow
            HStack {
                if let profile = manager.romProfiles[device.id]?.active {
                    Label("User \(profile.userID) · \(profile.name)", systemImage: "person.2.crop.square.stack")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                } else {
                    Text("Android profiles").font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Button("Profiles", action: showROMProfiles)
                    .buttonStyle(.bordered).controlSize(.small).disabled(!canUse || isRunning)
            }
            Divider()
            actions
            if let rotation = manager.profileRotation[device.id] {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let remaining = max(0, Int(ceil(rotation.switchAt?.timeIntervalSince(context.date) ?? 0)))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(rotation.wakeAt.map { "Theo ca nghỉ · chờ chuẩn bị \(rotation.next.name) lúc \($0.formatted(date: .omitted, time: .shortened))" }
                             ?? (rotation.switchAt == nil ? "Luân phiên · đang chuẩn bị \(rotation.profile.name)"
                             : rotation.mode == .restWindows ? "\(rotation.profile.name) · khung \(ThreadsLoop.Policy.rotation.windowLabel) · tiếp: \(rotation.next.name)"
                             : "\(rotation.profile.name) · đổi sau \(remaining / 60):\(String(format: "%02d", remaining % 60)) · tiếp: \(rotation.next.name)"))
                        if rotation.mode == .restWindows, let seconds = rotation.preparationSeconds {
                            Text("Dự phòng chuyển và chuẩn bị: ~\(Int(ceil(seconds / 60))) phút · tự tăng theo thời gian đo")
                        }
                    }.font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if let entries = manager.profileSchedules[device.id], !entries.isEmpty {
                    profileScheduleTable(entries)
                }
            } else if manager.romDevices.contains(device.id) {
                Button("Chạy nhiều profile theo ca nghỉ…") { rotationMode = .restWindows }
                    .buttonStyle(.borderedProminent).disabled(!canUse || isRunning || !manager.romCanMutate(device))
                    .help("Chọn từ hai profile trở lên. Mỗi profile một khung tối đa 2 giờ: tối đa 10 comment (5 giới thiệu, mỗi lần theo sau 1 thông thường) và 35 phút lướt feed; chạm giới hạn nào trước thì đóng Threads và nghỉ 2 giờ từ lúc đó (hết 2 giờ cũng nghỉ 2 giờ). Profile khác dùng máy trong lúc đó; profile lỗi bị tạm khóa riêng.")
                Button("Luân phiên nhiều profile…") { rotationMode = .turns }
                    .buttonStyle(.bordered).disabled(!canUse || isRunning || !manager.romCanMutate(device))
            }
            let updatingProfile = manager.updatingProfile.contains(device.id)
            Button(action: autoProfile) {
                HStack(spacing: 6) {
                    if updatingProfile { ProgressView().controlSize(.small) }
                    Label(updatingProfile ? "Đang đổi ảnh đại diện & bio…" : "Đổi ảnh đại diện & Bio",
                          systemImage: "person.crop.circle")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(!canOperate || isRunning || updatingProfile || manager.installingAPK.contains(device.id))
            .help("Tự động: AI tạo bio, chọn ngẫu nhiên một ảnh trong thư mục ảnh đại diện, rồi lưu cả hai trong Threads.")
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(isRunning || hasIssue ? tone.color.opacity(0.7) : Color(nsColor: .separatorColor),
                              lineWidth: isRunning || hasIssue ? 1.5 : 1)
        )
        .opacity(device.isReady ? 1 : 0.7)
        .sheet(item: $rotationMode) { mode in ROMProfileRotationSheet(device: device, manager: manager, fixedMode: mode) }
    }

    private var titleRow: some View {
        let number = manager.identities[device.id]?.number
        return HStack(alignment: .center, spacing: 10) {
            Group {
                if let number {
                    Text(number < 100 ? String(format: "%02d", number) : String(number))
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .minimumScaleFactor(0.6)
                } else {
                    Image(systemName: "iphone").font(.title3)
                }
            }
            .foregroundStyle(tone.color)
            .frame(width: 34, height: 34)
            .background(tone.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .help(number.map { "Số máy \($0)" } ?? "Chưa đặt số máy")
            .accessibilityLabel(number.map { "Số máy \($0)" } ?? "Chưa đặt số máy")

            Button(action: openIdentityEditor) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(manager.displayName(device)).font(.headline).lineLimit(1)
                        Image(systemName: "pencil").font(.caption2).foregroundStyle(.secondary)
                    }
                    Text(subtitle)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Bấm để đặt tên và số máy (lưu trên điện thoại)")
            .popover(isPresented: $editingIdentity, arrowEdge: .bottom) { identityEditor }

            Spacer(minLength: 6)

            tetherButton
            panelButton
            screenButton

            HStack(spacing: 5) {
                Circle().fill(tone.color).frame(width: 7, height: 7)
                Text(tone.label).font(.caption.weight(.medium))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tone.color.opacity(0.12), in: Capsule())
            .fixedSize()
        }
    }

    private var message: String {
        if !device.isReady && !isRunning {
            switch device.status {
            case "unauthorized": return "Mở khóa điện thoại và cho phép USB debugging."
            case "no permissions": return "Mac chưa có quyền truy cập thiết bị qua ADB."
            default: return activity?.progress.message ?? "Đã ngắt kết nối. Cắm lại điện thoại để tiếp tục."
            }
        }
        return activity?.progress.message ?? "Chưa chạy Threads."
    }

    private var activityBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if isRunning {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: hasIssue ? "exclamationmark.triangle.fill" : "info.circle")
                        .foregroundStyle(hasIssue ? Color.orange : Color.secondary)
                }
                Text(message)
                    .font(.callout)
                    .foregroundStyle(hasIssue ? Color.orange : Color.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .help(message)
            }
            if message.contains("AI") || message.contains("ADB") {
                Button {
                    DiagnosticLog.copyReport(device: "\(manager.displayName(device)) (\(device.serial))", message: message)
                    copiedLog = true
                } label: {
                    Label(copiedLog ? "Đã sao chép" : "Sao chép log",
                          systemImage: copiedLog ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.link)
                .font(.caption)
                .help("Sao chép chi tiết lỗi ADB và nội dung AI bị loại gần đây, để gửi cho người sửa lỗi")
                .task(id: copiedLog) {
                    guard copiedLog else { return }
                    try? await Task.sleep(for: .seconds(2))
                    copiedLog = false
                }
            }
            if isRunning {
                HStack(spacing: 8) {
                    if let fraction = activity?.progress.fraction {
                        ProgressView(value: fraction)
                    } else {
                        Spacer(minLength: 0)
                    }
                    if let next = manager.nextThreadsRun[device.id] {
                        Label { Text(next, style: .timer) } icon: { Image(systemName: "hourglass") }
                            .help("Thời gian còn lại trước lượt tiếp theo")
                            .fixedSize()
                    } else if let started = activity?.startedAt {
                        Label { Text(started, style: .timer) } icon: { Image(systemName: "clock") }
                            .help("Thời gian đã chạy")
                            .fixedSize()
                    }
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        // Fixed minimum height keeps every card in a row the same size.
        .frame(maxWidth: .infinity, minHeight: 54, alignment: .topLeading)
    }

    /// One line per profile of the rest-window runner: state, today's comments, and why it is locked.
    private func profileScheduleTable(_ entries: [ROMProfileSchedule.Entry]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(entries) { entry in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: Self.scheduleIcon(entry.phase))
                        .foregroundStyle(Self.scheduleColor(entry.phase))
                    VStack(alignment: .leading, spacing: 1) {
                        Text("\(entry.name) · User \(entry.userID) · \(entry.phaseLabel)").lineLimit(1)
                        Text("Hôm nay \(entry.commentsToday) comment · chu kỳ \(entry.cycle): \(entry.counts.label)"
                             + (entry.health.failures > 0 ? " · lỗi \(entry.health.failures)/\(ROMProfileSchedule.failuresBeforeDisable)" : ""))
                            .foregroundStyle(.secondary).lineLimit(1)
                        if let reason = entry.health.reason, entry.health.failures > 0 {
                            Text(reason).foregroundStyle(.orange).lineLimit(2).help(reason)
                        }
                    }
                    Spacer(minLength: 4)
                    if entry.phase == .disabled {
                        Button("Bật lại") { manager.enableScheduledProfile(device, profileID: entry.id) }
                            .buttonStyle(.bordered).controlSize(.mini)
                    }
                }
            }
        }
        .font(.caption)
        .padding(8)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private static func scheduleIcon(_ phase: ROMProfileSchedule.Entry.Phase) -> String {
        switch phase {
        case .active: return "play.circle.fill"
        case .preparing: return "arrow.triangle.2.circlepath"
        case .ready: return "circle"
        case .resting: return "moon.zzz"
        case .waiting: return "clock"
        case .retrying: return "exclamationmark.triangle.fill"
        case .disabled: return "xmark.octagon.fill"
        }
    }

    private static func scheduleColor(_ phase: ROMProfileSchedule.Entry.Phase) -> Color {
        switch phase {
        case .active, .preparing: return .green
        case .ready, .resting, .waiting: return .secondary
        case .retrying: return .orange
        case .disabled: return .red
        }
    }

    private var proxyRow: some View {
        HStack(spacing: 10) {
            let blocked = device.isReady ? manager.proxyBlockReason(device) : nil
            let phoneNetwork = manager.networkMode(device) == .phone
            Label {
                Text(manager.proxyAddress(device).map { phoneNetwork ? $0 + " · qua Wi-Fi/SIM" : $0 }
                     ?? "Chưa gắn proxy · cần gắn để thao tác")
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            } icon: {
                Image(systemName: blocked != nil ? "lock.fill" : phoneNetwork ? "wifi" : "network")
            }
            .foregroundStyle(blocked == nil ? Color.secondary : Color.orange)
            .help(blocked ?? (phoneNetwork ? "Đang ra internet qua proxy này, bằng Wi-Fi/SIM của điện thoại" : "Đang ra internet qua proxy này, bằng mạng của Mac qua cáp USB"))

            Spacer(minLength: 6)

            let comments = manager.commentsToday[device.id] ?? 0
            Label {
                Text("\(comments) bình luận hôm nay").monospacedDigit()
            } icon: {
                Image(systemName: "text.bubble")
            }
            .foregroundStyle(comments > 0 ? Color.primary : Color.secondary)
            .fixedSize()
            .help("Số bình luận đã bấm Đăng từ 0 giờ hôm nay")
        }
        .font(.caption)
    }

    /// Shown while the phone lacks Threads or Instagram; installs both from the APKs saved on the Mac.
    private func installAppsButton(_ missing: [AppBundles.App]) -> some View {
        let installing = manager.installingAPK.contains(device.id)
        return Button {
            Task { await manager.installBundledApps(device) }
        } label: {
            HStack(spacing: 6) {
                if installing { ProgressView().controlSize(.small) }
                Label(installing ? "Đang cài…" : "Cài " + missing.map(\.name).joined(separator: " & "),
                      systemImage: "square.and.arrow.down")
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .disabled(!canOperate || isRunning || installing)
        .help("Tải APK Gboard, Threads và Instagram (lần đầu, sau đó dùng lại trên Mac), kiểm tra SHA-256 rồi cài và đặt Gboard làm bàn phím mặc định. Máy đã có app cùng hoặc mới hơn sẽ được bỏ qua. Cần đủ ba app mới chạy được Threads.")
    }

    /// Picks one APK, several split APKs or an .apks/.xapk bundle and installs it on this phone.
    private func chooseAPK() {
        let panel = NSOpenPanel()
        panel.title = "Chọn APK để cài lên \(device.name)"
        panel.prompt = "Cài"
        panel.message = "Chọn một file .apk, nhiều file APK của cùng một app (split APK), hoặc file .apks/.xapk."
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = APKInstaller.extensions.compactMap { UTType(filenameExtension: $0) }
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        let files = panel.urls
        Task { await manager.installAPK(device, files: files) }
    }

    /// Model (when a custom name is the title) and serial; the number is shown in the badge.
    private var subtitle: String {
        let identity = manager.identities[device.id]
        if identity?.name == nil, identity?.number == nil { return "Chưa đặt tên, số máy · " + device.serial }
        var parts: [String] = []
        if manager.displayName(device) != device.name, device.name != device.serial { parts.append(device.name) }
        parts.append(device.serial)
        return parts.joined(separator: " · ")
    }

    // MARK: Name and number

    private func openIdentityEditor() {
        let identity = manager.identities[device.id]
        nameDraft = identity?.name ?? ""
        numberDraft = identity?.number.map(String.init) ?? ""
        identityError = nil
        editingIdentity = true
    }

    private var identityEditor: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Tên và số máy").font(.headline)
            TextField("Tên máy, ví dụ Máy 01", text: $nameDraft)
            TextField("Số máy", text: $numberDraft)
            Text("Lưu tại \(DeviceIdentity.path) trên điện thoại, cắm sang Mac khác vẫn giữ.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let identityError {
                Text(identityError).font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Hủy") { editingIdentity = false }
                Button(savingIdentity ? "Đang lưu…" : "Lưu") { Task { await saveIdentity() } }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(savingIdentity || !device.isReady)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(16)
        .frame(width: 300)
    }

    private func saveIdentity() async {
        let number = numberDraft.trimmingCharacters(in: .whitespaces)
        guard number.isEmpty || Int(number) != nil else {
            identityError = "Số máy phải là số nguyên."
            return
        }
        savingIdentity = true
        defer { savingIdentity = false }
        do {
            try await manager.saveIdentity(device, name: nameDraft, number: Int(number))
            editingIdentity = false
        } catch {
            identityError = error.localizedDescription
        }
    }

    /// How the phone reaches its proxy: over the USB cable (the Mac's network) or its own Wi-Fi/SIM.
    /// Click to switch between the two; right-click to reconnect.
    @ViewBuilder
    private var tetherButton: some View {
        let state = manager.tether[device.id]
        let mode = manager.networkMode(device)
        if state == .starting {
            ProgressView().controlSize(.small).frame(width: 18)
                .help(mode == .phone ? "Đang nối proxy qua Wi-Fi/SIM của điện thoại…" : "Đang nối proxy qua cáp USB…")
        } else if device.isReady {
            Button {
                Task { await manager.setNetworkMode(device, mode == .usb ? .phone : .usb) }
            } label: {
                Image(systemName: mode == .usb ? "cable.connector" : "wifi")
                    .foregroundStyle(tetherColor(state))
            }
            .buttonStyle(.borderless)
            .disabled(isRunning || manager.romDevices.contains(device.id) || !canUse)
            .help(manager.romDevices.contains(device.id) ? "Mạng do ROM Profiles quản lý, đổi proxy trong Profiles." : isRunning ? "Dừng chu kỳ Threads trước khi đổi mạng." : tetherHelp(state))
            .accessibilityLabel(mode == .usb ? "Chuyển sang Wi-Fi/SIM của điện thoại (vẫn qua proxy)" : "Chuyển sang mạng qua cáp USB (vẫn qua proxy)")
            .contextMenu {
                Button("Nối lại mạng") { Task { await manager.startTether(device) } }
                    .disabled(isRunning)
            }
        }
    }

    private func tetherColor(_ state: DeviceManager.TetherState?) -> Color {
        switch state {
        case .on, .phoneNetwork(ip: .some): return .green
        case .needsProxy, .failed, .phoneNetwork(ip: nil): return .orange
        default: return .secondary
        }
    }

    private func tetherHelp(_ state: DeviceManager.TetherState?) -> String {
        let toggle = " Bấm để chuyển mạng, chuột phải để nối lại."
        switch state {
        case .on(let ip):
            return "Qua proxy, dùng mạng của Mac qua cáp USB" + (ip.map { " · IP \($0)" } ?? "") + ". Wi-Fi và dữ liệu di động đã tắt." + toggle
        case .phoneNetwork(let ip):
            return (ip.map { "Qua proxy, dùng Wi-Fi/SIM của điện thoại · IP \($0)." }
                ?? "Đang kiểm tra internet qua proxy bằng Wi-Fi/SIM của điện thoại…") + toggle
        case .needsProxy:
            return "Chưa gắn proxy nên máy không có internet và mọi thao tác bị khóa. Bấm Proxy để gắn proxy." + toggle
        case .failed(let message):
            return "Lỗi mạng: \(message)" + toggle
        default:
            return "Qua proxy." + toggle
        }
    }

    /// Turns the phone's display panel off to save battery while everything keeps running, or back on.
    /// The choice is kept on the phone and holds through profile switches and reboots.
    @ViewBuilder
    private var panelButton: some View {
        let off = manager.screenOff.contains(device.id)
        let error = manager.screenErrors[device.id]
        if manager.screenBusy.contains(device.id) && error == nil && !off {
            ProgressView().controlSize(.small).frame(width: 18)
        } else {
            Button {
                Task { await manager.setScreenOff(device, !off) }
            } label: {
                Image(systemName: off ? "moon.fill" : "moon")
                    .foregroundStyle(error != nil ? Color.orange : off ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.borderless)
            .disabled(!device.isReady || manager.screenBusy.contains(device.id))
            .help((off ? "Màn hình đang tắt để đỡ pin, máy vẫn chạy bình thường; giữ tắt cả khi đổi profile. Bấm để bật lại."
                       : "Tắt màn hình để đỡ pin: máy vẫn chạy Threads, scrcpy vẫn xem được; giữ tắt cả khi đổi profile hay cắm lại.")
                  + (error.map { "\n\nLỗi gần nhất: \($0)" } ?? ""))
            .accessibilityLabel(off ? "Bật màn hình điện thoại" : "Tắt màn hình điện thoại")
        }
    }

    /// Opens or closes this phone's screen (scrcpy). Screens open only on request.
    private var screenButton: some View {
        let isOpen = manager.sessions[device.id] != nil
        let isClosing = manager.stopping.contains(device.id)
        return Button {
            if isOpen { manager.close(device) } else { manager.open(device) }
        } label: {
            Image(systemName: "display")
                .foregroundStyle(isOpen ? Color.accentColor : Color.secondary)
        }
        .buttonStyle(.borderless)
        .disabled(isClosing || (!isOpen && (!canOperate || !manager.scrcpyAvailable)))
        .help(isOpen ? "Đóng màn hình điện thoại" : "Mở màn hình điện thoại (scrcpy)")
        .accessibilityLabel(isOpen ? "Đóng màn hình" : "Mở màn hình")
    }

    private var actions: some View {
        HStack(spacing: 8) {
            Button(action: showInfo) {
                Image(systemName: "info.circle")
            }
            .help("Thông tin thiết bị và các phiên Threads gần đây")
            .accessibilityLabel("Thông tin")

            Button("Proxy", action: showProxy)
                .disabled(!canUse || isRunning)

            Menu {
                Button("Điều khiển thủ công", action: openManual)
                Divider()
                Button("Cài Gboard, Threads & Instagram") { Task { await manager.installBundledApps(device) } }
                Button("Cài APK…", action: chooseAPK)
                Button("Ảnh đại diện & Bio thủ công…", action: openProfile)
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Tùy chọn Threads")
            .disabled(!canOperate || isRunning || manager.installingAPK.contains(device.id) || manager.updatingProfile.contains(device.id))

            Spacer(minLength: 8)

            threadsButton
                .fixedSize()
                .help("Trong 3 giờ: 5 comment giới thiệu, mỗi lần theo sau bởi ngẫu nhiên 1–2 comment thông thường không ảnh; giờ gửi ngẫu nhiên. Hết khung nghỉ 4 giờ rồi lặp lại. Sau mỗi Đăng giữ Threads mở 1 phút rồi tắt. Giữ Phone Farm mở trên Mac; bấm Đóng để dừng.")
        }
        .buttonStyle(.bordered)
    }

    @ViewBuilder
    private var threadsButton: some View {
        if manager.canStopThreads(device) {
            Button {
                manager.stopThreads(device)
            } label: {
                Label(manager.stoppingThreads.contains(device.id) ? "Đang dừng…" : manager.profileRotation[device.id] != nil ? "Dừng luân phiên" : "Đóng", systemImage: "stop.fill")
            }
            .tint(.red)
            .disabled(manager.stoppingThreads.contains(device.id))
        } else {
            Button(action: runThreads) {
                Label("Chạy Threads", systemImage: "play.fill")
            }
            .disabled(!manager.canPrepareThreads(device))
            .buttonStyle(.borderedProminent)
            .disabled(!canOperate || isRunning)
        }
    }
}
#endif
