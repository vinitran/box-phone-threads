# Phone Farm cho macOS

Ứng dụng SwiftUI để xem các thiết bị Android mà ADB nhận diện. Mỗi thiết bị sẵn sàng có thể mở một cửa sổ scrcpy riêng để xem màn hình và điều khiển bằng chuột, bàn phím.

## Cài đặt và chạy

Cần macOS 13 trở lên, Swift 5.9 trở lên, Rust (`brew install rust`, để build relay gnirehtet), JDK 11 trở lên và Android SDK có Platform API 24 trở lên cùng Build Tools để build. Khi chạy app, cần ADB và scrcpy để điều khiển thiết bị. Có thể cài hai công cụ này bằng Homebrew.

```sh
brew install scrcpy
brew install --cask android-platform-tools
```

Từ thư mục dự án, chạy:

```sh
./scripts/build-app.sh
open ".build/Phone Farm.app"
```

App tìm ADB trong `PATH`, các thư mục Homebrew và MacPorts phổ biến, hoặc Android SDK ở `~/Library/Android/sdk`, `ANDROID_HOME` hay `ANDROID_SDK_ROOT`. Có thể chỉ định đường dẫn tuyệt đối bằng biến môi trường `ADB` hoặc `SCRCPY` khi chạy app từ terminal. App chuyển đường dẫn ADB đã chọn cho scrcpy để cả hai dùng cùng một bản ADB.

## Tải bản build từ GitHub

GitHub Actions (`.github/workflows/build-macos.yml`) build app universal cho Apple Silicon và Intel. **Mỗi lần push lên `main`** tạo một phiên bản mới: workflow lấy tag `v*` mới nhất, tăng số cuối (v0.1.0 → v0.1.1 → v0.1.2…), ghi số đó vào app và tạo GitHub Release. Lần đầu dùng phiên bản trong `scripts/Info.plist`. Để lên số lớn hơn, đẩy tag thủ công; các lần push sau tiếp tục tăng từ tag đó:

```sh
git tag v1.0.0
git push origin v1.0.0
```

Pull request chỉ build và để file zip trong mục **Artifacts** của tab **Actions**, không tạo Release. Nếu push liên tiếp khi bản trước đang build, GitHub chỉ giữ lần push mới nhất trong hàng đợi.

Mỗi Release kèm file `PhoneFarm-macOS-v<phiên bản>.zip` và mã SHA-256. Bản CI được ký ad hoc, chưa notarize, nên sau khi giải nén cần bỏ cờ cách ly của macOS trước khi mở lần đầu:

```sh
xattr -dr com.apple.quarantine "Phone Farm.app"
```

**Cập nhật trong app:** sau khi mở khóa, app kiểm tra phiên bản mới trên GitHub lúc khởi động và mỗi 6 giờ. Nút phiên bản nằm cạnh ô tìm kiếm: bấm để kiểm tra lại. Khi có bản mới, nút đổi thành **Cập nhật v…**; bấm và xác nhận thì app tải file zip, đối chiếu SHA-256, kiểm tra chữ ký và phiên bản, đóng app (dừng Threads đang chạy), thay bản cũ rồi tự mở lại. Thư mục chứa app phải cho phép ghi (ví dụ Applications của tài khoản quản trị). Bản v0.1.0 chưa có nút này nên cần tải thủ công một lần.

App vẫn hỏi mật khẩu khi mở và cần cài ADB, scrcpy như hướng dẫn ở trên.

## Sử dụng

1. Bật **USB debugging** trên điện thoại, kết nối USB và chấp nhận yêu cầu cấp quyền trên điện thoại. Thiết bị Wi-Fi sẽ xuất hiện nếu đã kết nối với ADB. [Hướng dẫn kết nối](https://github.com/Genymobile/scrcpy/blob/master/doc/connection.md)
2. Mỗi máy hiển thị thành một thẻ; số cột tự đổi theo độ rộng cửa sổ. Dùng bộ lọc **Tất cả / Đang chạy / Sẵn sàng / Cần chú ý** (kèm số lượng) hoặc ô tìm theo tên, serial khi có nhiều máy. Danh sách tự cập nhật khoảng 3 giây một lần. Có thể bấm **Làm mới** hoặc **⌘R** để cập nhật ngay.
3. Bấm biểu tượng màn hình trên dòng tên của thẻ máy để mở cửa sổ scrcpy; màn hình chỉ mở khi bạn bấm. Biểu tượng chuyển màu khi đang mở. Cửa sổ hiển thị model và serial để phân biệt các máy cùng model. Phiên mở từ app tắt âm thanh.
4. Bấm lại biểu tượng màn hình hoặc đóng trực tiếp cửa sổ scrcpy để kết thúc phiên.

## Cài Gboard, Threads và Instagram cho máy mới

Mỗi máy cần đủ **Gboard, Threads và Instagram** mới bấm được **Chạy Threads** (bình luận được gõ bằng Gboard tiếng Việt Telex). APK của ba app được lưu trên Cloudflare R2, mỗi app một thư mục (`gboard/`, `threads/`, `instagram/`) gồm các file APK (base và split) cùng `manifest.json` ghi phiên bản, Android tối thiểu và SHA-256 từng file. Khi mở khóa app và sau đó mỗi 6 giờ, Phone Farm đọc manifest, tải file còn thiếu hoặc đã đổi về `~/Library/Application Support/Phone Farm/apks/` và kiểm tra SHA-256. Trạng thái hiển thị ở biểu tượng **APK** cạnh nút phiên bản (bấm để kiểm tra lại). Không có mạng thì dùng bản đã tải gần nhất.

Khi một máy kết nối mà thiếu app nào, thẻ máy hiện nút **Cài …** với tên các app còn thiếu; mục **Cài Gboard, Threads & Instagram** cũng có trong menu **⋯**. App đã có bản cùng hoặc mới hơn trên máy được bỏ qua. Sau khi cài, Gboard được đặt làm bàn phím mặc định. Bản Gboard trên R2 (17.1.5, arm64-v8a) chạy từ Android 8.0; các app còn lại cần Android 9 trở lên. Sau khi cài cần mở Threads, Instagram để đăng nhập và thêm **Tiếng Việt** trong Gboard trên điện thoại.

Để phát hành bản APK mới: kéo APK từ một máy đã cài (`adb shell pm path <package>` rồi `adb pull`) hoặc giải nén file `.apkm`, tạo `manifest.json` cùng định dạng với `versionCode` mới và SHA-256 của từng file, rồi tải cả thư mục lên R2.

## Cài APK lên điện thoại

Mở menu **⋯** trên thẻ máy và chọn **Cài APK…**, rồi chọn file trên Mac. Có thể chọn một file `.apk`, nhiều file APK của cùng một app (split APK, ví dụ `base.apk` và các `split_config.*.apk`), hoặc file gói `.apks`/`.xapk`. Phone Farm cài bằng `adb install -r` (hoặc `install-multiple -r`), giữ dữ liệu app nếu máy đã có app. Sau khi cài, thẻ máy hiển thị kết quả và phiên bản Threads trên máy. Nếu máy đang có bản mới hơn hoặc app được ký bằng chữ ký khác, cần gỡ app cũ trước.

## Threads

Bấm **Đổi ảnh đại diện & Bio** trên thẻ thiết bị để đổi hồ sơ tự động, không cần xác nhận: AI tạo một câu bio, Phone Farm chọn ngẫu nhiên một ảnh trong thư mục ảnh đại diện (mặc định là bộ 8 ảnh đóng gói sẵn trong app, chép ra `~/Library/Application Support/Phone Farm/avatars/` ở lần dùng đầu; có thể thêm, xóa ảnh trong thư mục đó), chuyển sang điện thoại, chọn ảnh trong Threads, bấm Done ở khung cắt ảnh, rồi lưu bio và ảnh trong cùng một lần lưu Edit profile và kiểm tra bio trên trang hồ sơ. Thẻ thiết bị hiển thị từng bước; lỗi hiện thông báo. Nút bị khóa khi thiết bị ngoại tuyến, đang chạy chu kỳ tự động hoặc đang cài app.

Muốn tự nhập bio, xem trước hoặc đổi thư mục ảnh, chọn **⋯ → Ảnh đại diện & Bio thủ công…**: nhập bio rồi bấm **Cập nhật bio**; **Chọn ngẫu nhiên** để chọn ảnh khác, **Chọn thư mục…** để đổi nguồn (được lưu cho lần sau); **Đổi ảnh đại diện** chọn sẵn ảnh trong Threads để bạn căn chỉnh, bấm Done/Xong và lưu trên điện thoại.

Bấm **Chạy Threads** để bắt đầu chu kỳ tự động trên từng điện thoại. Mỗi lượt đọc ngẫu nhiên 5–10 bài gốc, bỏ các khối trả lời thụt vào và có nhãn trả lời trong feed. Lượt **giới thiệu** ưu tiên chủ đề đã lưu và dùng prompt giới thiệu; lượt **thông thường** chọn bài có nội dung rõ ràng để trao đổi, dùng prompt riêng không quảng bá và không đính kèm ảnh. AI chọn thêm một bài khác để thả tim. AI chỉ chọn bài và soạn nội dung; mở app, chờ feed, vuốt, tìm đúng bài, thả tim, gõ Telex, chọn ảnh và đăng đều chạy bằng code.

Mọi thao tác trên máy cần proxy, dù máy ra internet qua cáp USB hay Wi-Fi/SIM: khi máy chưa gắn proxy, hoặc chưa ra được internet qua proxy, các nút **Chạy Threads**, **Đổi ảnh đại diện & Bio**, mở màn hình, menu **⋯** (điều khiển thủ công, cài app, cài APK, hồ sơ thủ công) và nút cài Gboard/Threads/Instagram đều bị khóa; dòng proxy trên thẻ chuyển màu cam kèm lý do. Chỉ còn **Proxy**, **Thông tin** và sửa tên máy. Chu kỳ Threads đang chạy cũng dừng trước lượt tiếp theo nếu mất internet qua proxy.

Bấm Đăng xong app tính một lượt gửi, không tìm bình luận để xác nhận trên server. Mỗi chu kỳ có **khung hoạt động 3 giờ**, xếp ngẫu nhiên **5 comment giới thiệu**, sau mỗi comment giới thiệu là **ngẫu nhiên 1 hoặc 2 comment thông thường** (tổng 10–15 comment theo lịch). Sau mỗi lần bấm Đăng, app về Trang chủ, giữ Threads mở khoảng **60 giây** rồi tắt hẳn và chờ giờ gửi tiếp theo. Hết khung 3 giờ, tắt Threads và **nghỉ 4 giờ** rồi tạo lịch mới. Nếu hoàn tất các lượt sớm, vẫn chờ hết khung 3 giờ trước khi tính 4 giờ nghỉ. Cả Dev và Production dùng cùng lịch và cùng prompt giới thiệu cố định. Nếu tác vụ hoặc mạng chậm làm quá giờ, không đăng dồn để bù đủ chỉ tiêu; chặn lượt đăng mới khi đã hết khung, kể cả tại nút Đăng trên Android. Bộ đếm phân biệt giới thiệu và thông thường. Phone Farm phải tiếp tục chạy trên Mac; mỗi lần bấm Chạy bắt đầu một chu kỳ mới trong bộ nhớ. Bấm **Đóng** để hủy thao tác hoặc khoảng nghỉ và tắt Threads. Lỗi gửi không được tính thêm và dừng để tránh gửi lại bản nháp chưa rõ trạng thái.


Bấm **Cấu hình Threads** ở đầu cửa sổ để chọn Dev/Production và sửa chủ đề, prompt cố định, thư mục ảnh. Các mục dùng chung cho các điện thoại, lưu trong bảng `app_settings` của SQLite và áp dụng từ lượt tiếp theo. Cấu hình cũ mặc định Production. Danh sách mặc định có 29 chủ đề và bộ 16 ảnh. **Dev và Production cùng dùng một prompt giới thiệu cố định** đang lưu ở tab Prompt, không chọn ngẫu nhiên từ bộ 10 prompt cũ. Có thể sửa nội dung hoặc nhập một file TXT để thay prompt cố định. Bộ prompt cũ vẫn giữ trong dữ liệu để tương thích cấu hình trước. Comment thông thường dùng prompt riêng không quảng bá. Prompt được lưu nguyên văn; quy tắc không emoji/icon, viết số bằng chữ và không có dấu chấm ở cuối comment được áp dụng khi gọi AI. App bỏ dấu chấm hoặc dấu ba chấm còn sót ở cuối kết quả AI và trước khi gõ, kể cả với comment nhập thủ công; giữ dấu chấm giữa các câu.

Mỗi bình luận giới thiệu lấy ngẫu nhiên hai ảnh khác nhau, chèn `app_store.png` ở vị trí thứ hai và **chuyển mới đủ ba ảnh** vào một thư mục riêng trên Android. Kể cả khi trùng ảnh nguồn của lượt trước, mỗi lượt vẫn có ba tệp mới với chấm pixel mới, không dùng lại cache ảnh bình luận. Trước khi chọn, code xếp đúng bộ ba ảnh lên đầu thư viện, kiểm tra thứ tự và đủ ba ảnh trong màn hình soạn trước khi bấm Đăng. Nếu thiếu ảnh hoặc không xác minh được bài, app giữ bản nháp và dừng. Sau khi bấm Đăng, bộ ảnh được đưa vào hàng đợi SQLite để **tự xóa sau ít nhất 20 phút**. Phone Farm dọn nền khi app đang mở và điện thoại kết nối, kể cả khi không chạy chu kỳ mới; nếu mất kết nối hoặc đóng app, lịch dọn được giữ để thử lại lần sau. Chỉ xóa thư mục tạm của lượt đã gửi, giữ ảnh nguồn trên Mac, cache avatar và ảnh của bản nháp chưa gửi. Cả thao tác thủ công cũng gửi kèm ba ảnh mới và về Trang chủ sau khi bấm Đăng.

Mỗi lần chuyển ảnh sang Android, app tạo một bản PNG tạm với **3–6 chấm một pixel ở vị trí ngẫu nhiên**, áp dụng cho cả ảnh bình luận và avatar. Ảnh nguồn được giữ nguyên, chiều xoay được áp dụng vào bản chuyển. Avatar vẫn dùng cache riêng với SHA-256 nguồn và bản đã thêm chấm; cache này không nằm trong hàng đợi dọn ảnh bình luận. Tệp tạm trên Mac được dọn sau khi chuyển.

Mỗi lần bấm Đăng thành công (chu kỳ tự động hoặc điều khiển thủ công) được ghi vào bảng `comments` trong SQLite. Thẻ thiết bị hiển thị số bình luận của máy đó từ 0 giờ hôm nay theo giờ Mac, dòng tóm tắt ở đầu cửa sổ hiển thị tổng của tất cả máy.

Dòng thiết bị hiển thị thao tác hiện tại, tiến độ đọc bài, tiến độ gõ Telex, thời gian chạy và kết quả cuối phiên. Bộ gõ mô phỏng nhịp gõ bằng ngón cái: chờ 0,7–2 giây trước khi gõ, mỗi bình luận có tốc độ riêng, khoảng cách giữa hai phím quanh 140–260 ms theo phân bố lệch như người thật, dài hơn khi hai phím xa nhau, nhanh hơn khi bấm lặp cùng phím (`aa`, `dd`) và ngập ngừng trước phím dấu thanh ở cuối từ. Giữa các từ nghỉ khoảng 0,3 giây, thỉnh thoảng dừng 1–3,5 giây như đang nghĩ; sau dấu phẩy và hết câu nghỉ lâu hơn. Mỗi lần chạm giữ khoảng 85 ms, điểm chạm lệch quanh tâm phím và hơi thấp xuống như ngón cái. Bình luận 150 ký tự mất khoảng 60–90 giây. Khi Gboard đề xuất đổi sang từ khác, app chọn từ đúng trên thanh gợi ý trước khi gõ tiếp. App không kiểm tra nội dung ô bình luận: không đối chiếu chữ đã gõ với bình luận AI soạn và không đòi ô phải có chữ; nếu Gboard đổi chữ, app vẫn gõ tiếp và đăng. Trước khi bấm Đăng chỉ kiểm tra đúng bài, đúng tác giả và đủ ba ảnh.

Khi lỗi mạng tạm thời hoặc dịch vụ AI đang bận, app thử lại tối đa **5 lần sau lần gọi đầu tiên**, cách nhau đúng **30 giây**. Trạng thái hiển thị số lần thử lại. Mỗi yêu cầu AI chờ tối đa 3 phút. Bấm Dừng hủy cả thời gian chờ; lỗi khóa truy cập không được thử lại.

Khóa AI được mã hóa trong file `Resources/ai-key.enc.json` (AES-256-GCM, khóa giải mã sinh từ mật khẩu bằng PBKDF2-SHA256 600.000 vòng) và được đóng gói vào app. Mở app phải nhập mật khẩu; khóa sau khi giải mã chỉ nằm trong bộ nhớ, không ghi ra đĩa. File mã hóa có thể đưa lên git, nhưng ai có file đều có thể thử dò mật khẩu ngoại tuyến, nên hãy dùng mật khẩu dài và khó đoán. Khi phát triển có thể bỏ qua màn hình khóa bằng biến môi trường `PHONE_FARM_AI_KEY`.

Để tạo hoặc đổi khóa và mật khẩu, mở Terminal trong thư mục dự án và chạy lệnh sau, nhập khóa AI (nếu được hỏi) và mật khẩu ở lời nhắc ẩn, rồi build lại app:

```sh
".build/Phone Farm.app/Contents/MacOS/PhoneFarm" --encrypt-threads-key
./scripts/build-app.sh
```

Nếu SQLite còn khóa chưa mã hóa từ bản cũ, lệnh dùng khóa đó rồi xóa khỏi database.

Script build ký app bằng chứng chỉ **Apple Development** nếu có, hoặc chứng chỉ chỉ định bằng biến `PHONE_FARM_SIGN_IDENTITY`, để giữ nguyên danh tính app giữa các lần build.

## Nhiều profile trên một máy có ROM Profiles

Từ app local 0.1.44, luồng Threads và đổi bio tự bật/chọn Gboard, cấu hình Tiếng Việt và chọn đúng ngôn ngữ trước khi gõ. Chỉ thiếu Gboard thì app tự chuẩn bị gói bàn phím cho đúng profile. [Cách hoạt động và test trên máy thật](docs/gboard-auto-setup-2026-11-17.md).

Bản local 0.1.46 đã kiểm tra gõ tiếng Việt trên cả hai profile và chạy lượt tự động đầu tiên. Bổ sung lối khởi chạy hai profile có xác thực qua stdin khi Mac đang khóa màn hình. [Kết quả chạy đêm](docs/overnight-two-profile-2026-11-17.md).

Bấm **Profiles** trên thẻ máy để dùng các Android user thật của engine trong `~/Documents/rom`: tạo profile, chuyển lại profile cũ, gắn proxy HTTP riêng, sao lưu và ghi nhãn tài khoản Threads. App nhận diện engine trước khi chọn tuyến mạng; máy này dùng proxy ép tuyến trên điện thoại thay cho VPN cũ. Profile chưa có proxy không thể được kích hoạt từ app. Đăng nhập Threads một lần trong từng user; dữ liệu, ảnh, hàng đợi xóa ảnh và lịch sử reply được tách theo profile UUID. Chỉ một profile hoạt động trên một máy tại một thời điểm.

Xem [cách dùng, cơ chế khóa và giới hạn của tích hợp ROM Profiles](docs/rom-profiles-integration.md).

App local 0.1.43 thêm nút **Chạy 2 profile theo ca nghỉ…**: A chạy khung 3 giờ rồi B chạy trong lúc A nghỉ; chỉ đổi khi bàn giao ca và chuẩn bị sớm theo thời gian chuyển đo được. Giữ lựa chọn đổi mỗi 5 phút. [Kịch bản mẫu và kiểm tra](docs/two-profile-schedule-2026-11-17.md).

**Lướt feed trong lúc chờ (chỉ khi chạy đổi profile, cả theo ca nghỉ lẫn mỗi 5 phút):** sau mỗi lần bấm Đăng, Threads không tắt mà lướt feed suốt thời gian chờ lượt tiếp theo. Cứ 2,5–5 phút app bấm Trang chủ để tải bài mới ở đầu feed, đọc mỗi màn hình vài giây rồi vuốt tiếp, thỉnh thoảng thả tim một bài gốc (hai lần cách nhau 1–3 phút, khoảng 20–30 tim mỗi giờ). App cũng lướt khi chờ thử lại sau lỗi và khi đã xong các lượt nhưng chưa hết khung 3 giờ, chỉ đứng yên khi còn dưới 45 giây trước lượt kế tiếp. Không lướt được thì 1 phút sau thử lại, lịch bình luận không đổi. Thẻ máy hiện số bài đã xem và số tim. Trong 4 giờ nghỉ, Threads vẫn tắt. **Chạy Threads** thường không lướt: giữ Threads mở 60 giây sau khi đăng rồi tắt như trước.

**Username Threads của từng profile:** lần đầu một profile được chạy trong luồng đổi profile, app mở tab Trang cá nhân của Threads, đọc username và tên hiển thị (ví dụ `@maitrangg.27 · Mai Trang`) rồi về Trang chủ. Username được lưu riêng, không ghi đè nhãn bạn tự đặt, và hiện cạnh nhãn trong **Profiles**. Nút **Đọc từ Threads** cạnh **Lưu nhãn** đọc lại cho profile đang dùng. Bản Linux có lệnh `PhoneFarm --read-username SERIAL` để đọc riêng (không cần mật khẩu; chỉ chạy khi luồng tự động đang dừng).

**Link của comment và trả lời theo link:** sau khi một comment hoặc lời trả lời đăng xong (Threads báo "Posted"), app bấm **View** trên thông báo, tìm bài của chính profile đó (theo username; nếu có vài bài thì theo mấy chữ cuối), cuộn tới nút **Chia sẻ** khi cần, bấm **Sao chép liên kết**, rồi đọc link từ clipboard của profile và lưu cùng comment. Khi Threads chỉ báo đã đăng bằng thông báo hệ thống (không có nút View), app vào **Trang cá nhân → Replies** và lấy link của trả lời mới nhất của chính tài khoản đó, chỉ nhận bài vừa đăng (nhãn thời gian ≤ 5 phút, ưu tiên bài khớp mấy chữ cuối) để không bao giờ lấy nhầm link bài cũ. Không lấy được link thì comment vẫn được tính, log ghi lý do (`own_post_not_found`, `share_unavailable`…). Bản Linux có lệnh `PhoneFarm --reply-url SERIAL LINK "nội dung"`: mở thẳng bài hoặc comment theo link threads.com/threads.net (kể cả link `/share/`), gõ lời trả lời như comment thường, đăng, chờ Posted rồi in link của lời trả lời. Gõ được tag như `@meta.ai`: app gõ phần đầu tên (không có phím Telex nào làm đổi chữ), chọn đúng tên trong gợi ý của Threads và bảo đảm có dấu cách sau tag. Không có gợi ý hoặc Threads báo không tag được thì ô trả lời được xoá, không đăng gì. Nếu bảng "Agree to Meta AI terms" hiện ra, app bấm Continue. Lệnh này cũng không cần mật khẩu và chỉ chạy khi luồng tự động đang dừng.

Từ app 0.1.42 / engine 1.5.1, tạo profile mới **bắt buộc có proxy riêng**. Dán một dòng `host:port:username:password` trong Profiles; app tự kiểm tra HTTPS và đọc IP qua proxy trước khi tạo. Proxy thiếu, trùng hoặc lỗi sẽ dừng, không tạo Android user. Proxy lưu theo profile trên điện thoại. Xem [kết quả kiểm tra](docs/profile-proxy-2026-11-16.md).

Trong **Profiles**, có thể đặt tên/tạo profile với proxy riêng, hoặc chọn profile không hoạt động → **Xoá…**. Engine 1.5.0 bắt buộc sao lưu và xác nhận đúng user trước khi xoá; Owner và profile đang dùng được bảo vệ. Trên thẻ máy, bấm **Chạy tự động với đổi profile · 5 phút…**, chọn ít nhất hai profile để chạy lần lượt rồi lặp lại. Hết 5 phút, app ngắt lượt đang chạy, đóng Threads, sao lưu/chuyển và xác minh proxy của profile kế tiếp. Lịch bình luận và lịch nghỉ được giữ riêng khi quay lại từng profile. Xem [luồng mới và kết quả kiểm tra](docs/profile-rotation-2026-11-15.md).

**Luân phiên nhiều profile** (nút trên thẻ máy, hoặc **Luân phiên profile…** trên trang web, hoặc `--rotate-profiles auto SERIAL USER [USER …]`): chọn bao nhiêu profile cũng được, từ 1 đến giới hạn của máy, mỗi profile có proxy ép tuyến riêng. Lịch của từng profile lưu theo UUID trong SQLite: khung, số bình luận giới thiệu/thông thường, các lượt đã thử (không gửi lại), lúc được bình luận tiếp, lúc nghỉ đến, lúc được chạy gần nhất. Đổi profile hay khởi động lại vẫn chạy tiếp lịch cũ, không tạo lại quota.
- **Giới hạn mỗi profile:** một khung tối đa 2 giờ, trong đó tối đa 10 bình luận (5 giới thiệu, mỗi cái kèm 1 thông thường) và 35 phút lướt feed. Chạm giới hạn nào trước thì đóng Threads và nghỉ 2 giờ từ lúc đó. Hết 2 giờ cũng nghỉ 2 giờ. Không đăng dồn để bù.
- **Độ dài lượt** tính lại mỗi lượt theo số profile đang được chạy (không nghỉ, không bị khoá): 45–60 phút với 1–2 profile, 25–40 phút với 3–4, 15–25 phút từ 5 profile trở lên. Lượt không ngắn hơn 6 lần thời gian đổi profile đo được (tối đa bằng đầu trên của khoảng).
- **Trong lượt:** đổi profile, kiểm tra proxy và Gboard, rồi lướt feed và bình luận xen kẽ. 35 phút lướt của khung được chia đều cho các bình luận còn lại: trước mỗi bình luận lướt khoảng 3,5 phút (phần lướt còn lại chia cho số bình luận còn lại), hai bình luận cách nhau ít nhất 3 phút. Nhờ vậy khung không hết thời gian lướt trước khi đủ bình luận. Threads mở suốt lượt. Hết lượt thì làm xong thao tác đang dở, đóng Threads và tiến trình điều khiển rồi mới đổi. Khi bình luận, app không còn kiểm tra lại đúng bài hay đúng chữ: tìm bài, gõ và bấm Đăng.
- **Thứ tự lượt:** profile vừa hết nghỉ (khung mới) trước, rồi profile có bình luận đến hạn. Cùng hạng thì profile lâu chưa được chạy nhất đi trước. Profile đang nghỉ bị bỏ qua. Nếu mọi profile đều đang nghỉ, máy chờ profile sớm nhất, không đổi qua lại.
- **Khung sắp hết không đáng đổi:** profile chỉ còn chưa tới 4 lần thời gian đổi profile dùng được (sắp hết khung hoặc gần hết 35 phút lướt) thì kết thúc khung luôn và nghỉ, không đổi sang nó.
- **Mất ADB thì chờ rồi chạy tiếp:** `remote/phone-farm-supervise.sh` chỉ khởi động PhoneFarm khi điện thoại trả lời ADB. Nếu ADB rớt (cáp, hub USB, adb server), nó chờ bao lâu cũng được, sau 3 phút thử `adb reconnect`, cứ 15 phút khởi động lại adb server, ghi từng mốc vào `~/phone-farm-run-browse.log` (`ADB mất kết nối…`, `ADB đã kết nối lại sau …s`) rồi chạy tiếp ngay khi có lại. Lịch nghỉ và các bình luận đã gửi nằm trong SQLite nên chạy tiếp đúng chỗ cũ, không gửi lại. PhoneFarm thoát vì mất ADB không bị tính vào giới hạn 8 lần chạy lại; một lần chạy từ 15 phút trở lên thì đếm lại từ đầu. Trạng thái nằm ở `supervisor-state.json`, trang web hiện "Chờ ADB kết nối lại".
- **Quyền ảnh:** mỗi lần chuẩn bị profile, và trước khi Đổi ảnh đại diện & Bio, app tự `pm grant` quyền đọc/ghi ảnh cho Threads và Instagram của đúng user đó. Profile mới không bị hỏi quyền giữa lượt bình luận có ảnh hay lúc chọn ảnh đại diện. Chỉ cấp quyền ảnh, không cấp camera.
- **Lỗi:** lỗi riêng một profile (proxy, thiếu app, Gboard) chỉ khoá profile đó 1 giờ kèm lý do; lỗi 3 lần liên tiếp thì tắt. Hai profile khác nhau lỗi liên tiếp, hoặc chưa xác nhận đã dừng Threads và tiến trình cũ, thì dừng cả vòng. Lượt bình luận không rõ đã gửi hay chưa vẫn tính là đã thử, không đăng lại.

Kiểm tra Play Integrity trên máy Android 10 có root ngày 15/11/2026 mới đạt **BASIC**, chưa đạt **DEVICE/STRONG**. Kiểm tra profile/định danh của engine không phải chứng nhận Google. Xem [kết quả đo, bản sửa engine và cách hoàn tác mô-đun thử nghiệm](docs/play-integrity-check-2026-11-15.md). Phone Farm không tự cài mô-đun này lên các máy khác.

## Xem và điều khiển điện thoại qua web (bản Linux)

Thư mục `remote/` là trang web cho máy chạy bản Linux: lưới màn hình trực tiếp của mọi điện thoại ADB thấy (mỗi ô có số máy, model, profile và tài khoản Threads đang mở), bấm một ô để điều khiển máy đó ở màn hình lớn. Trong lúc điều khiển, ô của máy đó hiện **Đang điều khiển**. Cột bên phải có Bật màn hình, Nút nguồn, Xoay, Mở thông báo, Cài đặt nhanh, âm lượng, Chụp màn hình (tải PNG), Làm mới hình, ô **Gửi** chữ có dấu, và Đa nhiệm/Trang chủ/Quay lại. Chuột hoặc ngón tay trên màn hình lớn thành thao tác chạm (giữ, vuốt, nhiều ngón), chuột phải là Quay lại, cuộn chuột là cuộn. Mỗi sự kiện chạm mang thời điểm của trình duyệt, server phát lại đúng nhịp đó (trễ thêm 80 ms) nên mạng chập chờn không làm Android hiểu sai tốc độ vuốt. Vuốt ngang hai ngón trên trackpad thành một cú vuốt thật, để tab và ảnh trượt đúng một trang thay vì dừng giữa hai trang. Log ghi tóm tắt mỗi cú vuốt (`[input]`). Gõ phím thì Gboard trên máy tự bỏ dấu kiểu Telex (`camr` → `cảm`); dán (Cmd/Ctrl+V) hoặc ô Gửi đưa chữ vào clipboard của đúng profile đang mở rồi bấm Dán. Thanh trên cùng hiện vòng chạy tự động, nút **Dừng vòng chạy** / **Luân phiên profile…** và **Nhật ký**. **Luân phiên profile…** mở hộp chọn điện thoại và các profile sẽ chạy (mặc định là các profile của lần chạy trước; profile chưa có proxy ép tuyến riêng không chọn được). Server kiểm tra lại danh sách thật trên máy rồi chạy `remote/phone-farm-supervise.sh SERIAL USER…` trong tmux. Mật khẩu mở app lấy từ bộ nhớ server, hoặc hỏi một lần, và chỉ chuyển cho supervisor qua tmux buffer. Supervisor nhớ lựa chọn trong `last-run` để tự chạy lại. Dưới thanh trên cùng có bảng từng profile: đang chạy (hết lượt lúc nào), đang chuẩn bị, chờ lượt (bình luận tiếp lúc nào), nghỉ đến giờ nào, hoặc **cần kiểm tra** kèm lý do. Bảng cũng hiện số bình luận và số phút lướt trong khung hiện tại, giờ hết khung, và số bình luận hôm nay.

Khung **Profile trên máy** trong cột phải liệt kê các profile ROM (user, tài khoản Threads hoặc nhãn), có nút **Chuyển** và **+ Tạo profile mới** (tên, nhãn tài khoản, proxy `host:port:username:password`). Hai nút chạy lệnh `PhoneFarm --rom-switch SERIAL USER` / `PhoneFarm --rom-create SERIAL [TÊN] [NHÃN]` (proxy qua stdin) của bản Linux, cùng đoạn code với bảng Profiles của app Mac: gọi thử HTTPS qua proxy, không cho hai profile chung proxy, sao lưu profile đang dùng, kiểm tra chặn mạng sau khi chuyển. Trong lúc làm, máy đó khoá điều khiển và trang hiện từng bước; khi vòng tự động đang chạy thì hai nút bị tắt. Nút **Đổi proxy** gán proxy mới cho profile đang chọn trong danh sách, không cần chuyển sang profile đó. Nút chạy `echo "host:port:user:pass" | PhoneFarm --rom-set-proxy SERIAL USER`, cùng thao tác "Thay proxy" của app Mac: gọi thử HTTPS qua proxy mới, từ chối proxy trùng với profile khác, rồi đọc lại engine để chắc đã lưu đúng host:cổng. `PhoneFarm --rom-profiles SERIAL` in danh sách dạng JSON (chỉ host:port của proxy, không có mật khẩu); trang không gọi lệnh này trong lúc vòng tự động đang dùng máy.

Nút **Đổi ảnh đại diện & Bio** (đầu cột chức năng) làm đúng việc của nút cùng tên trên app Mac cho profile đang mở: AI viết bio, chọn ngẫu nhiên một ảnh trong thư mục ảnh đại diện (bản Linux dùng `~/.local/share/Phone Farm/avatars/`, lần đầu chép 8 ảnh có sẵn; ảnh chuyển lên máy có chấm pixel ngẫu nhiên qua ImageMagick), lưu cả hai trong Edit profile rồi kiểm tra bio trên trang hồ sơ. Bấm là chạy ngay, không hỏi gì: server nhớ mật khẩu mở app trong bộ nhớ sau lần nhập đầu (không ghi ra đĩa; server khởi động lại thì trang hỏi lại một lần) và chạy `echo "<mật khẩu>" | PhoneFarm --update-profile SERIAL`; máy khoá điều khiển và hiện từng bước trong lúc chạy, nút tắt khi vòng tự động đang chạy.

Nút **Tắt màn hình (máy vẫn chạy)** chỉ tắt tấm nền màn hình (helper `DisplayPower` trong `KeyboardReader.dex`, cùng lệnh SurfaceControl mà scrcpy dùng cho turn-screen-off): Android vẫn thức (máy để "stay awake khi cắm sạc"), vòng tự động, hình trên web và thao tác vẫn chạy bình thường, đỡ tốn pin. Bấm lại là **Bật màn hình**. Server nhớ trạng thái này theo từng máy (`~/.config/phone-farm-remote/screen-off.json`) và áp lại mỗi 45 giây, vì đổi user hay phiên scrcpy kết thúc có thể làm màn hình sáng lại; ô máy có biểu tượng mặt trăng khi đang tắt. Nút này dùng được cả lúc vòng tự động đang chạy. **Nút nguồn (khoá máy)** là phím nguồn thật: máy đi ngủ và khoá, nên trang hỏi lại trước khi bấm.

Điều khiển tay không chen vào lúc app đang làm việc: khi vòng tự động đang gõ, đăng, lấy link hay đổi profile, máy chủ từ chối mọi thao tác trên máy đó. Lúc vòng tự động chỉ chờ lượt hoặc lướt feed, trang nhắc trước và chỉ điều khiển sau khi bấm **Vẫn điều khiển**.

Hình lấy bằng server của scrcpy 5.0.1 (H.264 qua `adb forward`), giải mã trong trình duyệt bằng WebCodecs: Chrome, Edge, Safari mới, qua HTTPS hoặc `localhost`. Ô nhỏ là luồng 480px 8 hình/giây; máy đang điều khiển là 1280px 30 hình/giây. Trang không cần gói npm, chỉ cần Node 22:

```bash
cp /opt/homebrew/share/scrcpy/scrcpy-server remote/scrcpy-server   # hoặc scrcpy-server-v5.0.1 từ trang release của scrcpy
echo 'mật-khẩu-dài' | node remote/server.mjs set-password          # chỉ lưu bản băm scrypt
remote/start.sh                                                    # tmux "phone-web": server 127.0.0.1:8077 + Cloudflare Tunnel
```

Server chỉ nghe trên `127.0.0.1`; ra ngoài qua tunnel riêng `phonefarm-web` (`~/.cloudflared/phonefarm-web.yml`), không động vào tunnel SSH. Mọi trang và WebSocket cần đăng nhập (cookie 30 ngày, chặn 15 phút sau 8 lần sai, kiểm tra Origin). Nếu đặt Cloudflare Access cho tên miền, ghi `CF_ACCESS_TEAM=<team>.cloudflareaccess.com` và `CF_ACCESS_AUD=<AUD tag>` vào `~/.config/phone-farm-remote/env` rồi chạy lại `start.sh`: server kiểm tra chữ ký JWT của Access và bỏ qua trang mật khẩu (`REQUIRE_PASSWORD=1` để vẫn cần cả hai). Chữ gửi sang dùng `ClipboardSetter` trong `KeyboardReader.dex` (đặt clipboard theo user Android). Log: `~/phone-farm-web.log`, `~/phone-farm-web-tunnel.log`.

## Thư viện cấu hình thông tin máy

Mở **Thông tin → Thư viện cấu hình QA…** để đọc các thuộc tính hiện tại qua ADB, lưu hiện trạng, **Random & lưu profile**, đổi tên và chọn lại profile cũ. Mỗi profile lưu nguyên bộ giá trị và seed; chọn lại không random lần nữa. Có thể xuất/nhập JSON để chuyển thư viện sang Mac khác cho cùng điện thoại. Thư viện lưu riêng theo serial ADB tại `~/Library/Application Support/Phone Farm/device-profiles/`, được ghi nguyên tử; file lỗi không tự bị thay bằng thư viện trống.

**Thư viện này chỉ tạo/lưu/xem cấu hình kiểm thử; không áp dụng lên Android.** Nó hoạt động độc lập với nút Profiles dùng engine ROM ở trên. Các mẫu random là cấu hình QA với build ID `PFTEST.*`, `userdebug/test-keys`; fingerprint ghép đúng brand/product/device và các trường build. Bộ sinh v2 dùng seed cho model, locale/timezone và incremental, giữ phiên bản Android/SDK đã đọc. Mẫu model hiện có dành cho Android 10; OS khác giữ model đã chụp. Nút **Đồng bộ thuộc tính QA** sửa bản cũ và sao lưu nguyên file gốc. `serial` ở cấp thư viện là mã ADB của máy vật lý; UUID ở mỗi profile là định danh riêng. Seed không phải Android ID. Không có chức năng đổi IMEI, serial phần cứng, vượt Play Integrity hoặc khôi phục dữ liệu đăng nhập. Việc chọn một profile không thay đổi ROM, không khởi động lại máy và không xóa dữ liệu ứng dụng.

Xem [nghiên cứu ROM nền và công việc còn lại](docs/device-profiles-custom-rom.md).

## File nhận diện trên điện thoại

Mỗi điện thoại có thể lưu file `/sdcard/PhoneFarm/device.json` gồm **tên**, **số máy** và **proxy** của máy. Phone Farm đọc file khi máy kết nối: thẻ máy hiển thị tên và số máy, danh sách xếp theo số máy, ô tìm kiếm tìm được theo tên. Số máy hiển thị trong ô đầu thẻ, tên máy là tiêu đề thẻ. Bấm vào tên máy trên thẻ để sửa tên và số máy rồi **Lưu** (cũng sửa được trong **Thông tin → Nhận diện lưu trên điện thoại**). Khi **Áp dụng** proxy thành công, proxy (cả tài khoản và mật khẩu) được ghi vào file; **Gỡ proxy** xóa nó khỏi file.

Vì file nằm trên chính điện thoại, cắm sang Mac khác vẫn nhận ra máy: nếu file có proxy, Phone Farm dùng proxy đó trước proxy lưu trên Mac (hiển thị trên thẻ, điền sẵn trong cửa sổ Proxy, dùng cho cảnh báo chưa gắn proxy). Mật khẩu proxy trong file ở dạng chữ thường, ai đọc được bộ nhớ điện thoại đều xem được.

## Internet qua proxy: cáp USB hoặc Wi-Fi/SIM

Điện thoại luôn lên internet qua proxy của chính máy đó. Biểu tượng mạng trên thẻ chọn đường tới proxy: **qua cáp USB** (mạng của Mac, mặc định) hoặc **qua Wi-Fi/SIM** của điện thoại. Ở chế độ cáp USB, khi một máy kết nối, Phone Farm tự:

1. Cài app VPN **Phone Farm Tunnel** (`local.phonefarm.tunnel`, bản sửa từ [gnirehtet](https://github.com/Genymobile/gnirehtet), mã nguồn ở `android/tunnel/`, APK đóng gói sẵn trong app) nếu máy chưa có hoặc có bản cũ, gỡ app gnirehtet gốc nếu có, và cấp sẵn quyền VPN bằng `appops`, không cần bấm OK trên điện thoại.
2. Chạy trên Mac một relay riêng cho máy đó (cổng 31420, 31421, …). Toàn bộ lưu lượng của điện thoại đi qua cáp về relay. Relay mở mỗi kết nối TCP qua proxy của máy bằng HTTP `CONNECT` (có `Proxy-Authorization` khi proxy có tài khoản), nên website và Threads thấy IP của proxy. UDP bị chặn, trừ DNS (cổng 53) và NTP (cổng 123), vì proxy HTTP không chở được UDP; QUIC bị chặn nên app tự chuyển sang TCP qua proxy. Truy vấn DNS qua UDP đi thẳng từ Mac tới 8.8.8.8/1.1.1.1.
3. Tắt Wi-Fi và dữ liệu di động (`svc wifi disable`, `svc data disable`), xóa proxy hệ thống cũ và dừng cầu nối proxy cũ trên điện thoại.
4. Kiểm tra IP ra internet ngay trên điện thoại.

Relay là bản gnirehtet 2.5.1 có thêm phần proxy, nằm trong thư mục `gnirehtet-relay/` (giấy phép Apache 2.0, phần thêm ở `src/relay/upstream_proxy.rs`).

Biểu tượng cáp trên thẻ máy hiển thị trạng thái. Màu xanh: đang qua proxy (rê chuột để xem IP). Màu cam: lỗi, hoặc máy chưa có proxy (máy chưa gắn proxy không được lên internet qua cáp, không bao giờ dùng mạng của Mac). Khi thoát Phone Farm hoặc rút cáp, điện thoại không còn internet vì Wi-Fi và SIM đã tắt; mở lại app hoặc cắm lại cáp là tự nối lại.

**Qua Wi-Fi/SIM:** bấm biểu tượng cáp trên thẻ máy; biểu tượng đổi thành Wi-Fi. Phone Farm dừng relay trên Mac, tắt Wi-Fi và dữ liệu, khởi động lại app VPN với relay chạy ngay trong app trên điện thoại (cùng cách mở kết nối qua proxy bằng `CONNECT`, cùng việc chặn UDP trừ DNS và NTP), đợi VPN bật rồi mới bật lại Wi-Fi và dữ liệu, sau đó kiểm tra IP trên điện thoại. Như vậy app trên điện thoại không ra mạng ngoài proxy: proxy sai mật khẩu hoặc không kết nối được thì mọi kết nối bị từ chối, và app VPN không chịu bật khi không có proxy. Máy chưa gắn proxy thì Wi-Fi và dữ liệu bị tắt. Vì Wi-Fi đang bật, Phone Farm kiểm tra VPN mỗi 15 giây; nếu VPN tắt (bị dừng tay, app VPN bị đóng) thì Phone Farm tắt Wi-Fi và dữ liệu ngay, biểu tượng chuyển cam và thao tác bị khóa. Ở chế độ này điện thoại vẫn có internet qua proxy khi đóng Phone Farm hoặc rút cáp. Nhưng nếu khởi động lại điện thoại thì VPN không tự bật lại trong khi Wi-Fi vẫn bật, cho đến khi cắm lại vào Mac đang mở Phone Farm.

Bấm biểu tượng Wi-Fi để quay lại mạng qua cáp USB. Lựa chọn được nhớ theo từng máy trên Mac này, kể cả khi mở lại app. Không đổi được mạng khi máy đang chạy chu kỳ Threads. Chuột phải vào biểu tượng và chọn **Nối lại mạng** để nối lại mà không đổi chế độ.

Bấm **Proxy** để gắn proxy. Cửa sổ có một ô nhập `host:port:user:pass` hoặc `host:port` và tự điền lại proxy đã lưu. **Áp dụng** kiểm tra proxy từ Mac (HTTPS qua `CONNECT`, đúng cách relay dùng), lưu proxy rồi nối lại internet của điện thoại qua proxy mới (theo chế độ cáp USB hoặc Wi-Fi/SIM đang chọn). **Gỡ proxy** xóa proxy; điện thoại mất internet và mọi thao tác bị khóa cho đến khi gắn proxy mới.

Phone Farm lưu thiết bị, proxy gần nhất theo serial, kết quả phiên Threads và dấu vết chống bình luận lặp vào SQLite tại `~/Library/Application Support/Phone Farm/phone-farm.sqlite3`. SQLite lưu cả địa chỉ, tài khoản và mật khẩu proxy ở dạng chữ thường (chỉ khóa AI được mã hóa). Proxy lưu bởi bản cũ có mật khẩu trong Keychain không được đọc nữa: biểu tượng cáp báo lỗi, bấm **Proxy** và nhập lại. Bấm **Thông tin** để xem dữ liệu thiết bị và hai mươi phiên Threads gần đây. Thiết bị đã lưu tiếp tục xuất hiện với trạng thái ngoại tuyến khi ngắt kết nối. Khóa AI không lưu trong SQLite.

## Bàn phím Telex cho Threads

Trên điện thoại, chọn **Gboard tiếng Việt Telex** với bố cục QWERTY dọc, đầy đủ chiều rộng. Để giữ đúng chữ hoa và khoảng trắng, bắt đầu với bàn phím chữ thường và tắt tự viết hoa, tự sửa cùng tính năng chèn dấu chấm khi bấm cách hai lần. Phone Farm đọc vị trí phím qua Android Accessibility rồi chạm từng phím.

Bộ gõ hỗ trợ chữ tiếng Việt, chữ Latin, dấu cách, dấu phẩy, dấu chấm và xuống dòng. Với đoạn nhiều dòng, dùng ô nhập có phím **↵**.
