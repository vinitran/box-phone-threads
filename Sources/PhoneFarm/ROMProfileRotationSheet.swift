#if canImport(SwiftUI) && !PHONE_FARM_HEADLESS
import SwiftUI

struct ROMProfileRotationSheet: View {
    let device: AndroidDevice
    @ObservedObject var manager: DeviceManager
    let fixedMode: ROMProfileRotation.Mode?
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<String> = []
    /// Once the user ticks or unticks anything, the list read from the phone must not replace their choice.
    @State private var chosenByUser = false
    @State private var mode: ROMProfileRotation.Mode

    init(device: AndroidDevice, manager: DeviceManager, fixedMode: ROMProfileRotation.Mode? = nil) {
        self.device = device
        self.manager = manager
        self.fixedMode = fixedMode
        _mode = State(initialValue: fixedMode ?? .restWindows)
    }

    private var profiles: [ROMProfile] { manager.romProfiles[device.id]?.profiles ?? [] }
    private var validSelection: Bool {
        let minimum = mode == .turns ? 1 : 2
        return selected.count >= minimum
            && (try? ROMProfileRotation.ordered(profiles.filter { selected.contains($0.id) }, startingAt: nil, minimum: minimum)) != nil
    }
    /// Why the Start button is greyed out; nil when it can be pressed.
    private var blocker: String? {
        let minimum = mode == .turns ? 1 : 2
        if selected.count < minimum { return "Chọn ít nhất \(minimum) profile." }
        if !validSelection { return "Mỗi profile đã chọn cần proxy ép tuyến riêng, không trùng proxy với profile khác." }
        return manager.rotationStartBlocker(device)
    }
    private var checkingPhone: Bool { manager.romBusy.contains(device.id) || manager.romChecking.contains(device.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(fixedMode == .restWindows ? "Chạy nhiều profile theo ca nghỉ" : fixedMode == .turns ? "Luân phiên nhiều profile" : "Tự động đổi profile")
                .font(.title2.weight(.semibold))
            if fixedMode == nil {
                Picker("Kịch bản", selection: $mode) {
                    ForEach(ROMProfileRotation.Mode.allCases) { mode in Text(mode.title).tag(mode) }
                }.pickerStyle(.segmented)
            }
            Text("Mỗi profile một khung tối đa 2 giờ: tối đa 10 comment (5 giới thiệu, mỗi lần theo sau 1 thông thường) và 35 phút lướt feed; chạm giới hạn nào trước thì đóng Threads và nghỉ 2 giờ từ lúc đó (hết 2 giờ cũng nghỉ 2 giờ). Mỗi profile chỉ thực hiện lượt khi đang hoạt động; lịch được giữ khi chuyển qua lại.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text(mode == .restWindows
                 ? "Mỗi profile chạy hết khung của mình rồi nghỉ; máy chuyển cho profile đã chờ lâu nhất. Không đổi ở các khoảng chờ ngắn giữa comment. Nếu mọi profile còn nghỉ thì giữ nguyên máy; đo thời gian chuyển để chuẩn bị sớm cho ca tiếp theo. Lịch được lưu lại nên tắt app hay khởi động lại máy vẫn chạy tiếp đúng giờ nghỉ."
                 : "Mỗi lượt: \(ROMProfileRotation.turnLabel). Trong lượt: chuyển profile, kiểm tra proxy và Gboard, rồi bình luận cách nhau khoảng 2 phút lướt feed, giữ Threads mở cả lượt; mỗi 15 phút kiểm tra mạng và IP, mất mạng thì tự nối lại proxy (rồi Wi-Fi). Gửi đủ số bình luận của lượt thì làm xong thao tác đang dở, đóng Threads rồi mới đổi. Lượt tiếp theo: profile đến hạn sớm nhất. Khung mới của các profile bắt đầu lệch nhau đều trong chu kỳ 4 giờ (khung 2 giờ + nghỉ 2 giờ) để luôn có profile làm việc; một profile chờ ít nhất 30 phút giữa hai lượt của nó khi profile khác có việc. Thêm profile thì profile mới nhận chỗ trống kế tiếp, profile cũ giữ giờ. Profile chỉ còn vài phút dùng được trong khung thì kết thúc khung luôn thay vì đổi sang. Có thể chọn 1 profile.")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(profiles) { (profile: ROMProfile) in
                        Toggle(isOn: Binding(get: { selected.contains(profile.id) }, set: { enabled in
                            chosenByUser = true
                            if enabled { selected.insert(profile.id) } else { selected.remove(profile.id) }
                        })) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("\(profile.name) · User \(profile.userID)").fontWeight(.medium)
                                Text(profile.canRotate ? profile.proxy?.address ?? "" : profile.isDeleting ? "Đang xoá" : "Cần profile riêng với proxy ép tuyến")
                                    .font(.caption).foregroundStyle(profile.canRotate ? Color.secondary : Color.orange)
                                if let health = manager.scheduledHealth(device, profileID: profile.id), health.failures > 0 {
                                    Text((health.disabled ? "Đã tắt sau \(health.failures) lần lỗi" : "Đang tạm khóa sau \(health.failures) lần lỗi")
                                         + " · chạy lại sẽ bật lại. \(health.reason ?? "")")
                                        .font(.caption).foregroundStyle(Color.orange).lineLimit(2)
                                }
                            }
                        }.disabled(!profile.canRotate)
                    }
                }.padding(4)
            }.frame(minHeight: 150, maxHeight: 270)
            Text((mode == .turns ? "Chọn ít nhất 1 profile. " : "Chọn ít nhất 2 profile. ") + "Cài Gboard/Threads/Instagram và đăng nhập tài khoản riêng trước. Mỗi profile cần proxy riêng, kể cả Owner. "
                 + "Profile lỗi proxy, thiếu app hoặc Gboard bị tạm khóa 1 giờ rồi thử lại, lỗi 3 lần liên tiếp thì tắt; các profile khác vẫn chạy. Hai profile khác nhau lỗi liên tiếp, hoặc lỗi của máy, thì dừng cả luồng.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let blocker {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if checkingPhone { ProgressView().controlSize(.small) }
                    else { Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange) }
                    Text(blocker).font(.callout).foregroundStyle(checkingPhone ? Color.secondary : Color.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if let error = manager.romErrors[device.id] {
                // Not a blocker: the run checks each profile itself, but the operator should know what the phone reported.
                Text("Kiểm tra gần nhất trên điện thoại: \(error)").font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Đóng") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(mode == .restWindows ? "Chạy \(selected.count) profile theo ca nghỉ" : "Luân phiên \(selected.count) profile") {
                    manager.runRotatingThreads(device, profileIDs: selected, mode: mode)
                    if manager.runningThreads.contains(device.id) { dismiss() }
                }.buttonStyle(.borderedProminent)
                    .disabled(blocker != nil)
            }
        }.padding(22).frame(width: 590)
        .task {
            // Only the list: the run verifies each profile's network when it switches to it.
            await manager.reloadROMProfileList(device)
            // The reload can take a moment; a selection made meanwhile stays as it is.
            guard !chosenByUser else { return }
            let eligible = profiles.filter(\.canRotate)
            let ordered = (try? ROMProfileRotation.ordered(eligible, startingAt: manager.romProfiles[device.id]?.active?.id)) ?? eligible
            selected = Set(ordered.map(\.id))
        }
    }
}
#endif
