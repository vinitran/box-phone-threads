# Nhiều profile theo ca nghỉ — 17/11/2026

Mở rộng kịch bản **theo ca nghỉ** từ đúng 2 profile lên 2 profile trở lên trên một máy.
Lịch mỗi profile không đổi: khung 3 giờ (5 lượt giới thiệu, sau mỗi lượt 1–2 reply thông
thường), sau đó nghỉ 4 giờ. Kịch bản **Đổi mỗi 5 phút** giữ nguyên.

## Hai kịch bản

| | Theo ca nghỉ (`--run-profiles`) | Xoay theo lượt (`--rotate-profiles 15`) |
| --- | --- | --- |
| Máy ở với một profile | Cả khung 3 giờ | Một lượt khoảng 15–20 phút |
| Mỗi lần vào | Mọi comment trong khung | 1 comment, thêm comment thứ 2 nếu đã đủ khoảng cách và đến lịch trong lượt |
| Chọn profile | Profile đã chờ lâu nhất | Profile có comment đến lịch sớm nhất |

Cả hai giữ lịch riêng của từng profile (5 giới thiệu, mỗi cái theo sau bởi 1–2 reply thông thường,
trong khung 3 giờ, rồi nghỉ 4 giờ), khóa lỗi theo profile, và lưu lịch vào SQLite. Đổi qua lại giữa
hai kịch bản vẫn dùng chung lịch đã lưu.

### Một lượt (xoay theo lượt)

1. Chuyển profile, kiểm tra profile, proxy, Gboard (khoảng 2,5 phút; app đo và chuẩn bị sớm để profile vào đúng lúc comment đến lịch).
2. Comment theo lịch: đọc bài trên feed, chọn bài phù hợp, gõ và gửi.
3. Giữ Threads mở 1 phút, đóng. Nếu comment kế tiếp đến lịch trong thời gian lượt (sau khoảng nghỉ 3–5 phút giữa hai comment) và lượt chưa đủ 2 comment thì làm tiếp.
4. Hết lượt: đóng Threads, đổi profile.

- Mốc hết lượt chỉ chặn việc **bắt đầu** comment mới. Comment đang gõ hoặc đang gửi luôn được làm xong; thử lại sau lỗi cũng được làm xong.
- Chỉ vào profile khi có comment đến lịch. Chưa profile nào đến lịch thì giữ nguyên máy và chờ, không đổi profile chỉ để mở rồi đóng.
- Profile đã hết comment trong khung được tính nghỉ 4 giờ từ hạn khung ngay, không tốn một lần đổi profile.
- Với 4 profile, một vòng A → B → C → D → A mất khoảng 70–90 phút, nên mỗi profile được khoảng 2 lượt trong khung 3 giờ của nó. Comment nào đến hạn khung mà chưa tới lượt thì bỏ, không dồn sang khung sau.

Chế độ cũ "đổi mỗi 5 phút" (cắt ngang khi hết giờ, kể cả lúc đang gõ) đã bỏ.

## Chọn lượt (theo ca nghỉ)

Máy được giao cho profile **đã chờ lâu nhất** trong số profile đã nghỉ đủ, tức chạy vòng tròn
A→B→C→A. Từ 3 profile trở lên thì profile nào tới lượt cũng đã nghỉ đủ 4 giờ, nên máy không có
giờ rảnh. Một máy vẫn chỉ chạy được một profile mỗi lúc, nên tổng số lượt trên máy gần như
không tăng; thêm profile chỉ chia đều lượt ra.

Không đổi user giữa khung, khoảng 3 giờ mới đổi một lần, nên số lần đổi mỗi ngày không tăng
theo số profile.

## Cách ly lỗi theo profile

| Loại | Ví dụ | Xử lý |
| --- | --- | --- |
| Lỗi của profile | Proxy không qua kiểm tra (`notProtected`, `proxyTestFailed`, `proxyAuthentication`, `invalidProxy`, `proxyRequired`, `duplicateProxy`), thiếu app, chưa cấu hình được Gboard | Đóng Threads của profile đó, tạm khóa 1 giờ rồi thử chuẩn bị lại. Lỗi 3 lần liên tiếp thì tắt hẳn. Các profile khác chạy tiếp. |
| Proxy chết giữa khung | Một lượt lỗi, app hỏi IP ra ngoài qua proxy của profile (`proxy.egress`) 2 lần cách 10 giây, cả hai đều không được | Như lỗi của profile: đóng Threads, khóa 1 giờ, profile khác chạy. Slot đã nhận vẫn giữ; khung còn hạn thì chạy tiếp sau khi hết khóa. |
| Lỗi của máy | Mất adb, ROM engine bận hoặc không rõ kết quả, sai profile, không đóng được worker, lỗi trong khung chạy | Dừng cả luồng như trước. |
| Chốt an toàn | Hai profile **khác nhau** lỗi liên tiếp (chưa có lần chuẩn bị nào thành công xen giữa) | Coi như máy hoặc mạng có vấn đề, dừng cả luồng. |

- Proxy không qua kiểm tra thì profile đó **không bao giờ** mở Threads; chỉ là các profile khác không bị kéo dừng theo.
- Kiểm tra proxy (`network.verify`, `proxy.egress`) chỉ đọc. Quá thời gian chờ ở bước này là proxy chậm hoặc chết (`proxyUnreachable`, lỗi của profile), không còn bị coi là "không rõ kết quả" bắt máy phải đối chiếu lại.
- App đọc danh sách profile mỗi 15 giây. Profile đổi hoặc lớp chặn mạng hỏng thì dừng ngay như cũ; còn **đọc lỗi** thì phải lỗi 3 lần liền mới dừng. Trong lúc đó lớp chặn trên điện thoại vẫn chặn, và lượt nào cũng kiểm tra lại trước khi chạy (thử lại 1 lần sau 5 giây).
- Chuẩn bị thành công thì xóa số lần lỗi của profile đó.
- Mọi profile đã chọn đều bị tắt thì dừng và liệt kê lý do từng profile.
- Bật lại: nút **Bật lại** trên bảng của thẻ máy (có hiệu lực từ lượt kế tiếp, không cần dừng luồng), hoặc bấm chạy lại từ app (chạy từ app coi như bật lại các profile đã chọn). Lối CLI `--run-profiles` **giữ** trạng thái khóa, để một vòng tự khởi động lại không thử mãi profile hỏng.

## Lưu lịch

Lịch từng profile (chu kỳ, kế hoạch slot, slot đã nhận, số lượt, giờ nghỉ, giữ Threads mở 1
phút, khóa lỗi, số comment hôm nay) được lưu vào SQLite `app_settings`, key
`rom.schedule.<serial>.<profileID>`, sau mỗi thay đổi.

- Khởi động lại giữa khung: chạy tiếp đúng kế hoạch cũ. Slot đã nhận trước khi app tắt **không gửi lại**, vì có thể đã bấm Đăng.
- Profile đang nghỉ thì không chạy trước giờ nghỉ đã lưu.
- Profile đang dở khung khi app tắt được chạy tiếp **trước**, để phần còn lại của khung không bị trôi qua trong lúc profile khác chạy.
- Mở lại khi khung đã hết hạn: không gửi gì thêm, giờ nghỉ tính từ hạn của khung chứ không tính từ lúc mở lại.

## Trạng thái

Thẻ máy có bảng từng profile: đang chạy, đang chuẩn bị, sẵn sàng, nghỉ đến mấy giờ, tạm khóa
đến mấy giờ (kèm lý do), đã tắt; số comment hôm nay và tiến độ chu kỳ.
`automatic-run-status.json` có thêm mảng `profiles` cùng nội dung.

## CLI

```
echo "<mật khẩu>" | PhoneFarm --run-profiles SERIAL USER_A USER_B [USER_C …]
echo "<mật khẩu>" | PhoneFarm --rotate-profiles 15 SERIAL USER_A USER_B [USER_C …]
```

Tối đa 16 user khác nhau. Độ dài lượt 5–60 phút. `--run-two-profiles SERIAL A B` vẫn dùng được.

## Kiểm tra

Clock giả và callback, không đụng điện thoại hay tài khoản (`ROMProfileScheduleTests`):

- 3 profile qua 9 khung: thứ tự A,B,C lặp lại, không có thời gian chờ, không profile nào chạy trước khi nghỉ đủ
- Một profile lỗi proxy: bị đóng và tạm khóa, profile khác chạy, sau 1 giờ được chạy lại và xóa khóa
- Hai profile khác nhau lỗi liên tiếp thì dừng hết; lỗi của máy dừng ngay
- 3 lần lỗi thì tắt; mọi profile bị tắt thì dừng kèm lý do
- Dừng giữa khung rồi chạy lại: không lập kế hoạch lại, không gửi lại slot đã nhận, nghỉ đúng giờ đã lưu
- Lưu và đọc qua SQLite thật, tách theo máy; đếm comment trong ngày qua lúc đổi chu kỳ thật; khung quá hạn
- Profile dở khung chạy tiếp trước; profile vừa bấm Bật lại không bị bảng hiện lại là đã tắt
- Xoay theo lượt, 3 profile, nhiều chu kỳ với ThreadsLoop thật: A → B → C → A, mỗi lần vào có 1–2 comment, reply luôn sau giới thiệu của nó, không comment trước khi nghỉ đủ, không đổi profile khi đang gõ/gửi
- Hết lượt giữa lúc đang gửi: comment gửi xong, giữ mở 1 phút, đóng rồi mới nhường máy

Kết quả `swift test`: **93 test, 0 lỗi**, 1 test live bị bỏ qua.
