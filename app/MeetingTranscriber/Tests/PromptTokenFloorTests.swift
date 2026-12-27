@testable import ProtocolGen
import XCTest

/// The floor is judged against counts a real server gave: `usage.prompt_tokens`
/// of Ollama 0.40.25 for these invented transcripts, less what the chat template
/// adds, with Gemma 3, Llama 3.2 and Qwen 2.5 in that order.
final class PromptTokenFloorTests: XCTestCase {
    private struct Sample {
        let language: String
        let counts: [Int]
        let text: String
    }

    // swiftlint:disable line_length
    private static let samples: [Sample] = [
        Sample(
            language: "English", counts: [198, 184, 194],
            text: """
            [00:03] Speaker A: Good morning everyone, thanks for joining. I would like to go through the schedule for the spring release first and then talk about the open questions from the customer workshop.
            [00:16] Speaker B: Sure. The translation work is almost finished, but two of the integration tests still fail on the older machines, and nobody has found the reason yet.
            [00:27] Speaker C: I looked at that yesterday evening. It seems the network drive disconnects after a while, so the second half of the files never arrives. We could simply copy everything beforehand.
            [00:41] Speaker A: That sounds reasonable. How long would it take, and who is responsible for keeping the copies up to date?
            [00:49] Speaker B: Probably two days, maybe three. I can take care of it, provided that somebody else prepares the presentation for Thursday.
            """,
        ),
        Sample(
            language: "German", counts: [236, 275, 285],
            text: """
            [00:03] Sprecher A: Guten Morgen zusammen, danke fürs Kommen. Ich würde gerne zuerst den Zeitplan für die Frühjahrsversion durchgehen und danach die offenen Fragen aus dem Kundenworkshop besprechen.
            [00:16] Sprecher B: Gerne. Die Übersetzungen sind fast fertig, aber zwei der Integrationstests schlagen auf den älteren Rechnern immer noch fehl, und bisher hat niemand die Ursache gefunden.
            [00:27] Sprecher C: Das habe ich mir gestern Abend angeschaut. Anscheinend trennt sich das Netzlaufwerk nach einer Weile, deshalb kommt die zweite Hälfte der Dateien nie an. Wir könnten einfach vorher alles kopieren.
            [00:41] Sprecher A: Das klingt vernünftig. Wie lange würde das dauern, und wer ist für die Aktualisierung der Sicherungskopien verantwortlich?
            [00:49] Sprecher B: Wahrscheinlich zwei Tage, vielleicht drei. Ich kann mich darum kümmern, vorausgesetzt, jemand anderes bereitet die Präsentation für die Geschäftsführung am Donnerstag vor.
            """,
        ),
        Sample(
            language: "Russian", counts: [234, 266, 286],
            text: """
            [00:03] Участник А: Доброе утро, коллеги, спасибо, что пришли. Сначала я хотел бы обсудить график весеннего выпуска, а потом перейти к открытым вопросам после встречи с заказчиком.
            [00:16] Участник Б: Хорошо. Перевод почти закончен, но два интеграционных теста по-прежнему не проходят на старых компьютерах, и причину пока никто не нашёл.
            [00:27] Участник В: Я посмотрел на это вчера вечером. Похоже, сетевой диск через некоторое время отключается, поэтому вторая половина файлов так и не приходит. Можно просто скопировать всё заранее.
            [00:41] Участник А: Звучит разумно. Сколько времени это займёт и кто отвечает за обновление резервных копий?
            [00:49] Участник Б: Наверное, два дня, может быть, три. Я могу этим заняться при условии, что кто-то другой подготовит презентацию для руководства к четвергу.
            """,
        ),
        Sample(
            language: "Chinese", counts: [188, 204, 179],
            text: """
            [00:03] 发言人甲：大家早上好，感谢各位参加会议。我想先过一遍春季版本的时间安排，然后讨论客户研讨会上留下的问题。
            [00:16] 发言人乙：好的。翻译工作基本完成了，但是有两个集成测试在旧电脑上仍然失败，目前还没有人找到原因。
            [00:27] 发言人丙：我昨天晚上看了一下。网络硬盘好像过一段时间就会断开，所以后半部分文件一直没有传过来。我们可以提前把所有内容复制好。
            [00:41] 发言人甲：听起来很合理。这需要多长时间？谁负责更新备份？
            [00:49] 发言人乙：大概两天，也许三天。我可以负责这件事，前提是有其他人准备星期四给管理层的演示文稿。
            """,
        ),
    ]
    // swiftlint:enable line_length

    func testARealCountIsNeverTakenForACut() {
        for sample in Self.samples {
            for count in sample.counts {
                XCTAssertLessThanOrEqual(PromptTokenFloor.tokens(in: sample.text), count, sample.language)
                XCTAssertFalse(PromptTokenFloor.showsACut(reported: count, for: [sample.text]), "\(sample.language) \(count)")
            }
        }
    }

    /// Ollama keeps at most half of a prompt it cuts. That is noticed right from
    /// the limit in English, German and Russian; in Chinese, where the tokenizers
    /// differ more per character, from somewhat above it.
    func testWhatACutLeavesIsNoticed() {
        for sample in Self.samples {
            let kept = sample.language == "Chinese" ? 0.44 : 0.5
            for count in sample.counts {
                let reported = Int(Double(count) * kept)
                XCTAssertTrue(PromptTokenFloor.showsACut(reported: reported, for: [sample.text]), "\(sample.language) \(count)")
            }
        }
    }

    /// Every text sent counts, the system prompt as much as the transcript.
    func testTheFloorIsTheSumOfTheTexts() {
        XCTAssertFalse(PromptTokenFloor.showsACut(reported: 4, for: ["one two three four"]))
        XCTAssertTrue(PromptTokenFloor.showsACut(reported: 4, for: ["one two three four", "five"]))
    }

    func testWhatCounts() {
        let expected: [(String, Int)] = [
            ("", 0),
            ("  \n\n ", 0),
            ("don't stop", 2),
            ("[00:16] Speaker", 6), // [ 00 : 16 ] Speaker
            ("e-mail", 2), // the hyphen goes with the letters behind it
            ("wait ... what?!", 4),
            ("1234567", 1),
            ("cafe\u{301} noir", 2),
            ("می\u{200C}خواهم", 1),
            ("我们讨论预算", 2),
            ("使用API", 1),
            ("สวัสดีครับ", 2),
            ("안녕하세요 여러분", 2),
        ]
        for (text, tokens) in expected {
            XCTAssertEqual(PromptTokenFloor.tokens(in: text), tokens, text)
        }
    }
}
