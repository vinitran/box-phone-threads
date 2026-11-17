#if canImport(SwiftUI)
import SwiftUI

struct ROMProfileRotationSheet: View {
    let device: AndroidDevice
    @ObservedObject var manager: DeviceManager
    let fixedMode: ROMProfileRotation.Mode?
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<String> = []
    @State private var mode: ROMProfileRotation.Mode

    init(device: AndroidDevice, manager: DeviceManager, fixedMode: ROMProfileRotation.Mode? = nil) {
        self.device = device
        self.manager = manager
        self.fixedMode = fixedMode
        _mode = State(initialValue: fixedMode ?? .restWindows)
    }

    private var profiles: [ROMProfile] { manager.romProfiles[device.id]?.profiles ?? [] }
    private var validSelection: Bool {
        selected.count >= 2
            && (try? ROMProfileRotation.ordered(profiles.filter { selected.contains($0.id) }, startingAt: nil)) != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(fixedMode == .restWindows ? "Chạy nhiều profile theo ca nghỉ" : fixedMode == .turns ? "Xoay theo lượt · ~\(Int(ROMProfileRotation.secondsPerProfile / 60)) phút mỗi profile" : "Tự động đổi profile")
                .font(.title2.weight(.semibold))
            if fixedMode == nil {
                Picker("Kịch bản", selection: $mode) {
                    ForEach(ROMProfileRotation.Mode.allCases) { mode in Text(mode.title).tag(mode) }
                }.pickerStyle(.segmented)
            }
            Text("Dùng cùng logic Chạy Threads: lịch 5 lượt giới thiệu trong 3 giờ, xen kẽ 1–2 reply thông thường rồi nghỉ 4 giờ. Mỗi profile chỉ thực hiện lượt khi đang hoạt động; lịch được giữ khi chuyển qua lại.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text(mode == .restWindows
                 ? "Mỗi profile chạy khung 3 giờ rồi nghỉ 4 giờ; máy chuyển cho profile đã chờ lâu nhất. Không đổi ở các khoảng chờ ngắn giữa comment. Nếu mọi profile còn nghỉ thì giữ nguyên máy; đo thời gian chuyển để chuẩn bị sớm cho ca tiếp theo. Lịch được lưu lại nên tắt app hay khởi động lại máy vẫn chạy tiếp đúng giờ nghỉ."
                 : "Mỗi lượt khoảng \(Int(ROMProfileRotation.secondsPerProfile / 60)) phút: chuyển profile và kiểm tra proxy, Gboard; comment theo lịch riêng của profile (đọc bài trước khi reply), thêm comment thứ hai nếu đã đủ khoảng cách và còn thời gian; giữ Threads mở 1 phút sau khi gửi rồi đóng. Không bao giờ đổi khi đang gõ hoặc gửi. Máy đi tới profile có comment đến lịch sớm nhất, bỏ qua profile đang nghỉ; nếu chưa profile nào đến lịch thì không đổi. Lịch được lưu lại như chế độ theo ca nghỉ.")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(profiles) { (profile: ROMProfile) in
                        Toggle(isOn: Binding(get: { selected.contains(profile.id) }, set: { enabled in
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
            Text("Chọn ít nhất 2 profile. Cài Gboard/Threads/Instagram và đăng nhập tài khoản riêng trước. Mỗi profile cần proxy riêng, kể cả Owner. "
                 + "Profile lỗi proxy, thiếu app hoặc Gboard bị tạm khóa 1 giờ rồi thử lại, lỗi 3 lần liên tiếp thì tắt; các profile khác vẫn chạy. Hai profile khác nhau lỗi liên tiếp, hoặc lỗi của máy, thì dừng cả luồng.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Đóng") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(mode == .restWindows ? "Chạy \(selected.count) profile theo ca nghỉ" : "Xoay \(selected.count) profile theo lượt") {
                    manager.runRotatingThreads(device, profileIDs: selected, mode: mode)
                    if manager.runningThreads.contains(device.id) { dismiss() }
                }.buttonStyle(.borderedProminent)
                    .disabled(!validSelection || !manager.romCanMutate(device) || manager.romNeedsReconcile.contains(device.id))
            }
        }.padding(22).frame(width: 590)
        .task {
            await manager.refreshROMProfiles(device)
            let eligible = profiles.filter(\.canRotate)
            let ordered = (try? ROMProfileRotation.ordered(eligible, startingAt: manager.romProfiles[device.id]?.active?.id)) ?? eligible
            selected = Set(ordered.map(\.id))
        }
    }
}
#endif
