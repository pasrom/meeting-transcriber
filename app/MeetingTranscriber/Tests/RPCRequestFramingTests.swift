#if !APPSTORE
    @testable import Automation
    @testable import MeetingTranscriber
    import XCTest

    /// The connection reader's pure decisions: where a head ends and what to do
    /// with the body. The raw-socket side is in `DebugRPCServerConnectionTests`.
    final class RPCRequestFramingTests: XCTestCase {
        private typealias Framing = RPCRequestFraming

        private func head(_ headers: [String: String]) -> HTTPRequest.Head {
            HTTPRequest.Head(method: "POST", path: "/v1/jobs", headers: headers)
        }

        // MARK: - Decision table

        func testRequestWithoutBodyIsSmall() {
            XCTAssertEqual(Framing.decide(head: head([:]), headLength: 40, guardRejection: nil), .small(bodyLength: 0))
        }

        func testFailedGuardRefusesASmallRequestWithoutReadingItForTheRoute() {
            // A caller without the token never gets a body read for routing, so
            // it cannot hold the connection by sending that body slowly; the
            // refusal still reads the declared 100 bytes before answering.
            let decision = Framing.decide(
                head: head(["content-length": "100"]), headLength: 40, guardRejection: .unauthorized(),
            )
            XCTAssertEqual(decision, .reject(.unauthorized(), declaredBodyLength: 100))
        }

        func testRequestExactlyAtTheCapIsSmall() {
            let decision = Framing.decide(
                head: head(["content-length": "\(Framing.maxRequestBytes - 40)"]), headLength: 40, guardRejection: nil,
            )
            XCTAssertEqual(decision, .small(bodyLength: Framing.maxRequestBytes - 40))
        }

        func testRequestOneByteOverTheCapIs413() {
            let declared = Framing.maxRequestBytes - 39
            let decision = Framing.decide(head: head(["content-length": "\(declared)"]), headLength: 40, guardRejection: nil)
            XCTAssertEqual(decision, .reject(.payloadTooLarge(), declaredBodyLength: declared))
        }

        func testFailedGuardWinsOver413() {
            let decision = Framing.decide(
                head: head(["content-length": "\(8 << 20)"]), headLength: 40, guardRejection: .unauthorized(),
            )
            XCTAssertEqual(decision, .reject(.unauthorized(), declaredBodyLength: 8 << 20))
        }

        func testFailedGuardWinsOver411And400() {
            XCTAssertEqual(
                Framing.decide(head: head(["transfer-encoding": "chunked"]), headLength: 40, guardRejection: .forbidden()),
                .reject(.forbidden(), declaredBodyLength: nil),
            )
            XCTAssertEqual(
                Framing.decide(head: head(["content-length": "-1"]), headLength: 40, guardRejection: .unauthorized()),
                .reject(.unauthorized(), declaredBodyLength: nil),
            )
        }

        func testChunkedRequestIs411AtAnySize() {
            // Was routed with an empty body before.
            XCTAssertEqual(
                Framing.decide(head: head(["transfer-encoding": "chunked"]), headLength: 40, guardRejection: nil),
                .reject(.lengthRequired(), declaredBodyLength: nil),
            )
            // 411 comes before a malformed or oversized Content-Length.
            XCTAssertEqual(
                Framing.decide(
                    head: head(["transfer-encoding": "chunked", "content-length": "x"]), headLength: 40, guardRejection: nil,
                ),
                .reject(.lengthRequired(), declaredBodyLength: nil),
            )
        }

        func testMalformedContentLengthIs400() {
            // A non-numeric value was read as 0 before, a negative one hung the
            // connection.
            for raw in ["abc", "-1", "+5", "1.5", "", " 5", "99999999999999999999999"] {
                XCTAssertEqual(
                    Framing.decide(head: head(["content-length": raw]), headLength: 40, guardRejection: nil),
                    .reject(.badRequest(), declaredBodyLength: nil),
                    "Content-Length \(raw.debugDescription)",
                )
            }
        }

        func testHugeDeclaredLengthIs413WithoutOverflow() {
            let decision = Framing.decide(head: head(["content-length": "\(Int.max)"]), headLength: 40, guardRejection: nil)
            XCTAssertEqual(decision, .reject(.payloadTooLarge(), declaredBodyLength: Int.max))
        }

        // MARK: - Over the connection cap

        private static let overCapacity = HTTPResponse.serviceUnavailable("too many connections\n")

        func testOverCapacityRefusesEvenASmallRequest() {
            let decision = Framing.decide(head: head([:]), headLength: 40, guardRejection: nil, overCapacity: Self.overCapacity)
            XCTAssertEqual(decision, .reject(Self.overCapacity, declaredBodyLength: 0))
        }

        func testFailedGuardWinsOverOverCapacity() {
            // A caller without the token learns nothing about the limits.
            let decision = Framing.decide(
                head: head([:]), headLength: 40, guardRejection: .unauthorized(), overCapacity: Self.overCapacity,
            )
            XCTAssertEqual(decision, .reject(.unauthorized(), declaredBodyLength: 0))
        }

        func testOverCapacityWinsOverTheSizeChecks() {
            XCTAssertEqual(
                Framing.decide(
                    head: head(["transfer-encoding": "chunked"]), headLength: 40, guardRejection: nil,
                    overCapacity: Self.overCapacity,
                ),
                .reject(Self.overCapacity, declaredBodyLength: nil),
            )
            XCTAssertEqual(
                Framing.decide(
                    head: head(["content-length": "\(8 << 20)"]), headLength: 40, guardRejection: nil,
                    overCapacity: Self.overCapacity,
                ),
                .reject(Self.overCapacity, declaredBodyLength: 8 << 20),
            )
        }

        // MARK: - Head accumulator

        private static let request = Data(
            ("POST /v1/jobs HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 4\r\n"
                + "Authorization: Bearer t\r\n\r\nbody").utf8,
        )

        private func feed(_ pieces: [Data]) -> (outcome: Framing.HeadAccumulator.Outcome, buffer: Data) {
            var accumulator = Framing.HeadAccumulator()
            var outcome = Framing.HeadAccumulator.Outcome.needMore
            for piece in pieces {
                outcome = accumulator.append(piece)
                if outcome != .needMore { break }
            }
            return (outcome, accumulator.buffer)
        }

        private var expectedHead: HTTPRequest.Head {
            HTTPRequest.Head(
                method: "POST", path: "/v1/jobs",
                headers: ["host": "127.0.0.1", "content-length": "4", "authorization": "Bearer t"],
            )
        }

        func testHeadInOnePieceCompletes() {
            let result = feed([Self.request])
            XCTAssertEqual(result.outcome, .complete(expectedHead, headLength: Self.request.count - 4))
            XCTAssertEqual(result.buffer, Self.request)
        }

        func testEveryTwoWaySplitGivesTheSameHead() {
            let whole = feed([Self.request]).outcome
            for cut in 1 ..< Self.request.count {
                let pieces = [Self.request.prefix(cut), Self.request.dropFirst(cut)].map { Data($0) }
                XCTAssertEqual(feed(pieces).outcome, whole, "split at \(cut)")
            }
        }

        func testByteByByteGivesTheSameHead() {
            let pieces = Self.request.map { Data([$0]) }
            XCTAssertEqual(feed(pieces).outcome, feed([Self.request]).outcome)
        }

        func testHeadOverTheCapWithoutTerminatorOverflows() {
            let result = feed([Data(repeating: UInt8(ascii: "A"), count: Framing.maxRequestBytes + 1)])
            XCTAssertEqual(result.outcome, .overflow)
        }

        func testHeadUpToTheCapWithoutTerminatorWaits() {
            let result = feed([Data(repeating: UInt8(ascii: "A"), count: Framing.maxRequestBytes)])
            XCTAssertEqual(result.outcome, .needMore)
        }

        func testTerminatorPastTheCapOverflows() {
            var bytes = Data("GET / HTTP/1.1\r\nX: ".utf8)
            bytes.append(Data(repeating: UInt8(ascii: "x"), count: Framing.maxRequestBytes))
            bytes.append(Data("\r\n\r\n".utf8))
            XCTAssertEqual(feed([bytes]).outcome, .overflow)
        }

        func testUnparsableHeadIsMalformed() {
            XCTAssertEqual(feed([Data("GET\r\n\r\n".utf8)]).outcome, .malformed)
        }

        // MARK: - Upload route

        private func upload(_ headers: [String: String], path: String = "/v1/upload?filename=a.wav") -> HTTPRequest.Head {
            HTTPRequest.Head(method: "POST", path: path, headers: headers)
        }

        /// Its body goes to a file whatever its size, so a body far over the
        /// 64 KiB in-memory cap is spooled, not refused.
        func testUploadThatPassesTheGuardsIsSpooled() {
            let decision = Framing.decide(head: upload(["content-length": "\(8 << 20)"]), headLength: 60, guardRejection: nil)
            XCTAssertEqual(decision, .spool(bodyLength: 8 << 20))
        }

        func testUploadWithFailedGuardsIsRefused() {
            let decision = Framing.decide(
                head: upload(["content-length": "\(8 << 20)"]), headLength: 60, guardRejection: .unauthorized(),
            )
            XCTAssertEqual(decision, .reject(.unauthorized(), declaredBodyLength: 8 << 20))
        }

        /// A limit other than the default, so the test fails if the reader's
        /// limit is ignored.
        func testUploadOverItsLimitIs413() {
            let headers = ["content-length": "1001"]
            XCTAssertEqual(
                Framing.decide(head: upload(headers), headLength: 60, guardRejection: nil, uploadLimit: 1000),
                .reject(.payloadTooLarge(), declaredBodyLength: 1001),
            )
            XCTAssertEqual(
                Framing.decide(head: upload(["content-length": "1000"]), headLength: 60, guardRejection: nil, uploadLimit: 1000),
                .spool(bodyLength: 1000),
            )
        }

        /// Without `Content-Length` the stored size is unknown up front: 411,
        /// where any other route reads an empty body.
        func testUploadWithoutContentLengthIs411() {
            XCTAssertEqual(
                Framing.decide(head: upload([:]), headLength: 60, guardRejection: nil),
                .reject(.lengthRequired(), declaredBodyLength: 0),
            )
            XCTAssertEqual(Framing.decide(head: head([:]), headLength: 40, guardRejection: nil), .small(bodyLength: 0))
        }

        func testOnlyAPostToTheUploadPathIsSpooled() {
            let get = HTTPRequest.Head(method: "GET", path: "/v1/upload", headers: ["content-length": "10"])
            XCTAssertEqual(Framing.decide(head: get, headLength: 40, guardRejection: nil), .small(bodyLength: 10))
            let other = upload(["content-length": "10"], path: "/v1/uploads")
            XCTAssertEqual(Framing.decide(head: other, headLength: 40, guardRejection: nil), .small(bodyLength: 10))
        }

        func testExpectContinueIsRecognised() {
            XCTAssertTrue(Framing.expectsContinue(upload(["expect": "100-Continue"])))
            XCTAssertFalse(Framing.expectsContinue(upload([:])))
        }
    }
#endif
