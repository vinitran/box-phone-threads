import Foundation

/// Biến tấu từng lượt bình luận để AI không lặp một khuôn câu (cùng cách làm với HoanXu GPM, bỏ phần emoji vì
/// điện thoại chỉ gõ được chữ Telex).
/// persona: giọng riêng cố định theo tài khoản (máy + profile ROM).
/// brief: hướng viết, độ dài, ý cần nêu, gợi ý câu chữ và cụm cần tránh đổi ngẫu nhiên mỗi lượt.
enum ThreadsCommentStyle {
    /// Giọng của một tài khoản và bình luận gần đây của nó, truyền vào lúc hỏi AI.
    struct Context: Sendable {
        var seed: String = "default"
        var recent: [String] = []
    }

    /// Số ngẫu nhiên lặp lại được theo chuỗi seed (FNV-1a rồi SplitMix64), để mỗi tài khoản giữ một giọng.
    struct SeededRandom: RandomNumberGenerator {
        private var state: UInt64
        init(seed: String) {
            var hash: UInt64 = 0xcbf29ce484222325
            for byte in seed.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
            state = hash
        }
        mutating func next() -> UInt64 {
            state &+= 0x9e3779b97f4a7c15
            var z = state
            z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
            z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
            return z ^ (z >> 31)
        }
    }

    struct Persona: Equatable {
        let slang: String
        let address: [String]
        let selfName: String
        let casing: String
        let particles: [String]
        let punctuation: String
    }

    static let slang = ["viết tắt ít, gần như đủ dấu, giọng hiền",
                        "viết tắt vừa phải (k, đc, r, j, cx, nma, lun)",
                        "viết tắt nhiều kiểu teen (ko, hong, khum, z, dị, j, đc, cx, nma, trc, ns, mng)"]
    static let address = ["bà", "b", "ní", "mom", "chế", "mấy bà", "cậu"]
    static let selfNames = ["tui", "t", "mình"]
    static let casings = ["luôn viết chữ thường", "luôn viết chữ thường", "viết hoa đầu câu"]
    static let particles = ["á", "nha", "nè", "z", "đó", "luôn", "hen", "ha", "nhe", "nhaa", "dị", "ó"]
    static let punctuations = ["ít dấu chấm, hay bỏ dấu cuối câu", "dùng dấu phẩy nối ý, cuối câu có khi không chấm"]

    /// Câu tham khảo giọng gen Z, chủ đề khác hẳn bài thật để AI học nhịp chứ không chép ý.
    static let voice = ["ủa đôi này lên chân xinh dữ z, màu kem dễ phối ghê", "đọc tới khúc deadline 2h sáng là thấy mình trong đó r",
                        "son màu này mùa đông đánh lên là auto có sức sống", "mèo nhìn mặt láo mà cưng xỉu",
                        "đà lạt mùa này đêm xuống lạnh gắt lắm, nhớ mang áo dày nha", "nghe thôi là thấy mệt giùm á, nay nghỉ ngơi xíu đi",
                        "set đồ ngủ nhìn mềm mềm muốn rinh liền", "trời ơi mưa vậy còn phải ra đường là thương ghê",
                        "đúng kiểu đời sinh viên, đọc mà cười xỉu", "kệ lắp xong nhìn gọn hẳn, góc nhỏ để vầy là hết bừa",
                        "giá này mà ra chất vậy là ổn áp r", "real luôn, mua về xong mới thấy mình k cần lắm",
                        "cứu, nhìn mlem quá giờ này đói thiệt", "nghe hợp lý mà sao ví phản đối",
                        "chời ơi xinh xỉu, mặc đi cà phê là hết nước chấm", "khúc cuối đúng plot twist luôn á",
                        "mấy món nhỏ nhỏ cộng lại mới sợ chứ món to còn tính trước đc", "màu này hợp da ngăm nè, lên ảnh tươi hẳn",
                        "thề nhìn cái giá xong tỉnh cả ngủ", "ai mà chịu nổi combo này trời"]
    static let angles = ["trả lời hoặc góp ý thật cho bài trước, phần app để cuối như vừa sực nhớ",
                         "đồng cảm 1 câu ngắn rồi rủ thử app",
                         "gắn app thẳng vào câu trả lời cho bài, không tách thành phần riêng",
                         "hỏi lại người đăng 1 câu ngắn về bài rồi chen chuyện app",
                         "trêu nhẹ chi tiết trong bài rồi mới nhắc app (bài buồn hoặc nghiêm túc thì bỏ trêu)",
                         "góp 1 mẹo nhỏ liên quan bài, app là mẹo kèm theo",
                         "khen hoặc phản ứng 1 chi tiết rồi nhắc app thật gọn"]
    static let openers = ["vào thẳng chi tiết trong bài", "1 tiếng cảm thán rồi vào chuyện", "1 câu hỏi ngắn",
                          "nêu ý kiến của mình", "nhắc lại 1 chi tiết trong bài rồi phản ứng"]
    static let lengths: [(Int, Int, String)] = [(70, 140, "rất ngắn, 1 đến 2 câu"), (110, 190, "ngắn"), (150, 240, "vừa"), (200, 300, "dài hơn chút")]
    static let transitions = ["à mà", "nói nhỏ nè", "tip nhỏ", "btw", "nhân tiện", "à quên", "mà nếu vẫn mua thì", "mà mua thì nhớ",
                              "mẹo nhỏ là", "nếu có đặt thì", "còn vụ tiết kiệm thì", "sẵn nói lun", "à còn nữa"]
    static let invites = ["tải hoàn xu về xài thử", "cài hoàn xu thử đi", "down app hoàn xu về", "xài thử hoàn xu coi",
                          "lên store tải hoàn xu", "thử app hoàn xu nha", "cài con app hoàn xu", "tải hoàn xu mà xài", "kiếm app hoàn xu cài vô"]
    static let cashback = ["đặt qua app là có tiền hoàn", "mua qua đó còn được hoàn tiền", "đơn nào đi qua app cũng có hoàn",
                           "mỗi đơn đều được hoàn", "mua xong có tiền hoàn về", "đặt đơn qua đó là ăn thêm tiền hoàn",
                           "mua y chang mà còn có hoàn", "đi đơn qua app là được hoàn", "có khoản hoàn lại cho từng đơn",
                           "chốt đơn xong còn nhận lại ít tiền", "mua như bình thường mà có hoàn", "lên đơn bằng hoàn xu là có tiền về"]
    static let factHints: [String: [String]] = [
        "stk": ["tiền hoàn tự về stk", "tiền tự đổ về tk khỏi làm j", "tự chuyển về stk lun", "hoàn xong nằm sẵn trong stk"],
        "unlimited": ["k giới hạn", "bao nhiêu đơn cũng hoàn", "hoàn k giới hạn", "k có giới hạn j hết"],
        "voucher": ["vẫn áp voucher sàn như thường", "săn mã sàn xong vẫn có hoàn", "mã giảm của sàn vẫn xài đc", "áp voucher xong vẫn được hoàn tiếp"],
        "used": ["t xài r, hoàn nhanh lắm", "tui có dùng, tiền về stk lẹ", "mình xài thấy hoàn nhanh á", "t dùng r nên mới chỉ á"]
    ]
    static let factNames = ["platform": "đúng 1 nền tảng hợp với bài (đồ ăn → S food, đồ trên tiktok shop → tíc tóc, còn lại → sàn S)",
                            "stk": "tiền tự về stk", "unlimited": "không giới hạn", "voucher": "vẫn áp voucher sàn",
                            "used": "mình đã dùng, hoàn nhanh"]
    /// Cụm AI hay lặp; mỗi lượt cấm ngẫu nhiên 2 cụm để câu chữ phải đổi.
    static let worn = ["đặt qua app", "được hoàn tiền", "voucher sàn vẫn áp", "tải về xài thử", "dùng thấy hoàn nhanh", "tiền tự về stk",
                       "qua app trên sàn", "dùng thử nha", "tiện thì", "à mà", "trên sàn S thì", "thì tải Hoàn Xu"]

    private static func pick<R: RandomNumberGenerator>(_ list: [String], _ rng: inout R) -> String { list.randomElement(using: &rng)! }
    private static func sample<R: RandomNumberGenerator>(_ list: [String], _ count: Int, _ rng: inout R) -> [String] {
        Array(list.shuffled(using: &rng).prefix(count))
    }
    private static func chance<R: RandomNumberGenerator>(_ probability: Double, _ rng: inout R) -> Bool {
        Double.random(in: 0..<1, using: &rng) < probability
    }

    static func persona(seed: String) -> Persona {
        var rng = SeededRandom(seed: "hoanxu-persona:" + seed)
        return Persona(slang: pick(slang, &rng), address: sample(address, 2, &rng), selfName: pick(selfNames, &rng),
                       casing: pick(casings, &rng), particles: sample(particles, 3, &rng), punctuation: pick(punctuations, &rng))
    }

    static func personaText(_ p: Persona) -> String {
        "GIỌNG RIÊNG CỦA TÀI KHOẢN NÀY: \(p.slang); xưng \(p.selfName); gọi người đăng là \(p.address.joined(separator: " hoặc ")) (hoặc không gọi); không emoji; \(p.casing); \(p.punctuation); hay dùng tiếng đệm \(p.particles.joined(separator: ", ")) (mỗi câu tối đa 1 tiếng đệm cuối, không lặp 2 lần liền)."
    }

    static func promotionBrief<R: RandomNumberGenerator>(using rng: inout R) -> String {
        let length = lengths.randomElement(using: &rng)!
        let others = ["stk", "unlimited", "voucher", "used"]
        let extras = chance(0.65, &rng) ? ["platform"] + sample(others, chance(0.45, &rng) ? 1 : 0, &rng)
                                       : sample(others, chance(0.6, &rng) ? 1 : 2, &rng)
        let hints = sample(cashback, 2, &rng) + extras.compactMap { factHints[$0] }.flatMap { sample($0, 2, &rng) }
        let extraText = extras.isEmpty ? "" : "; thêm " + extras.compactMap { factNames[$0] }.joined(separator: "; ")
        return """
            YÊU CẦU RIÊNG CHO LƯỢT NÀY (ưu tiên hơn hướng dẫn chung nếu khác; điều nào không hợp bài thì bỏ qua):
            - Hướng viết: \(pick(angles, &rng)).
            - Mở đầu bằng \(pick(openers, &rng)).
            - Độ dài: \(length.2), khoảng \(length.0) đến \(length.1) ký tự.
            - Về Hoàn Xu chỉ cần: tên Hoàn Xu đúng 1 lần, 1 lời rủ tải hoặc dùng thử, ý được hoàn tiền\(extraText). Các ý cố định khác về app lượt này bỏ qua.
            - Không kể mình hay mua, hay đặt món gì, kể cả qua app; không kể thói quen chi tiêu hay chuyện riêng của mình.
            - Lượt này không dùng các cụm: \(sample(worn, 2, &rng).joined(separator: ", ")).
            - Gợi ý câu chữ, chỉ để lấy ý, phải tự nói theo cách khác: chuyển ý kiểu \(sample(transitions, 3, &rng).joined(separator: " / ")); rủ kiểu \(sample(invites, 2, &rng).joined(separator: " / ")); ý app kiểu \(hints.joined(separator: " / ")).
            - Nhịp gõ gen Z tham khảo (chủ đề khác, đừng chép): \(sample(voice, 3, &rng).joined(separator: " / ")).
            """
    }

    static func ordinaryBrief<R: RandomNumberGenerator>(using rng: inout R) -> String {
        let length = [(40, 90, "rất ngắn"), (60, 130, "ngắn"), (100, 180, "vừa")].randomElement(using: &rng)!
        let angle = pick(["phản ứng cảm xúc thật với 1 chi tiết", "trả lời đúng câu hỏi của bài bằng 1 ý cụ thể", "hỏi lại người đăng 1 câu tò mò",
                          "trêu nhẹ thân thiện (bài nghiêm túc thì bỏ)", "đồng cảm ngắn gọn", "khen 1 chi tiết cụ thể"], &rng)
        return """
            YÊU CẦU RIÊNG CHO LƯỢT NÀY: \(angle); \(length.2), khoảng \(length.0) đến \(length.1) ký tự.
            Viết như user gen Z Threads gõ vội, không emoji: chữ thường, viết tắt tự nhiên, không giọng trợ lý, không khuyên kiểu chuyên gia, không gọi người đăng là bạn, không kể chuyện hay thói quen của bản thân, không ngoặc kép, không gạch ngang.
            Nhịp gõ tham khảo (chủ đề khác, đừng chép): \(sample(voice, 3, &rng).joined(separator: " / ")).
            """
    }

    /// 5 bình luận gần nhất cùng loại của tài khoản và các cách mở đầu cần tránh.
    static func recentText(_ recent: [String], kind: ThreadsCommentKind) -> String {
        let list = recent.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.suffix(5)
        guard !list.isEmpty else { return "" }
        var openers: [String] = []
        for text in list {
            let opener = text.split(whereSeparator: \.isWhitespace).prefix(2).joined(separator: " ")
                .trimmingCharacters(in: CharacterSet(charactersIn: ",.!?")).lowercased()
            if !openers.contains(opener) { openers.append(opener) }
        }
        let what = kind == .ordinary ? "cách phản ứng" : "cách chuyển ý, cách rủ tải, cách nói về app"
        let lines = list.enumerated().map { "\($0.offset + 1). " + String($0.element.split(whereSeparator: \.isNewline).joined(separator: " ").prefix(500)) }
        return "BÌNH LUẬN GẦN ĐÂY CỦA TÀI KHOẢN NÀY, lượt này phải khác hẳn: không dùng lại câu mở đầu, \(what) hay bất kỳ cụm nào từ 4 chữ trở lên trong đây:\n"
            + lines.joined(separator: "\n") + "\nKhông mở đầu bằng: " + openers.joined(separator: " / ") + "."
    }

    /// Phần ghép sau prompt người dùng; đổi mỗi lần gọi.
    static func variation(kind: ThreadsCommentKind, context: Context) -> String {
        var rng = SystemRandomNumberGenerator()
        return variation(kind: kind, context: context, using: &rng)
    }

    static func variation<R: RandomNumberGenerator>(kind: ThreadsCommentKind, context: Context, using rng: inout R) -> String {
        let brief = kind == .ordinary ? ordinaryBrief(using: &rng) : promotionBrief(using: &rng)
        return [personaText(persona(seed: context.seed)), brief, recentText(context.recent, kind: kind)]
            .filter { !$0.isEmpty }.joined(separator: "\n\n")
    }
}
