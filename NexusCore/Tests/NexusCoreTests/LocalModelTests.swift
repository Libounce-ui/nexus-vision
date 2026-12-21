import XCTest
@testable import NexusCore

/// v0.5 ia-locale — catalogue, téléchargement (machine d'états, reprise, espace), intégrité (SHA-256),
/// consignes et image, mémoire, choix du moteur.
final class LocalModelTests: XCTestCase {

    // MARK: Catalogue

    func testCatalogVariantsArePinnedAndConsistent() {
        XCTAssertEqual(Set(LocalModelCatalog.all.map(\.id)).count, LocalModelCatalog.all.count)
        for variant in LocalModelCatalog.all {
            XCTAssertEqual(variant.revision.count, 40, "révision = commit git complet")
            XCTAssertFalse(variant.files.isEmpty)
            XCTAssertEqual(Set(variant.files.map(\.name)).count, variant.files.count)
            for file in variant.files {
                XCTAssertNotNil(ModelIntegrity.normalizedChecksum(file.sha256), file.name)
                XCTAssertEqual(file.sha256, file.sha256.lowercased())
                XCTAssertGreaterThan(file.size, 0)
                XCTAssertNotNil(variant.downloadURL(for: file))
            }
            // Fichiers indispensables au chargement MLX hors ligne.
            for required in ["config.json", "tokenizer.json", "tokenizer_config.json", "model.safetensors"] {
                XCTAssertNotNil(variant.file(named: required), "\(variant.id) : \(required)")
            }
            XCTAssertTrue(variant.license.hasPrefix("Apache-2.0"))
            XCTAssertEqual(variant.folderName, "\(variant.id)-\(variant.revision.prefix(12))")
        }
        XCTAssertNotNil(LocalModelCatalog.vision.file(named: "preprocessor_config.json"))
        XCTAssertTrue(LocalModelCatalog.vision.acceptsImages)
        XCTAssertFalse(LocalModelCatalog.compact.acceptsImages)
    }

    func testCatalogSizesMatchTheChoiceOfAboutTwoGigabytes() {
        XCTAssertEqual(LocalModelCatalog.vision.totalBytes, 1_793_482_500)
        XCTAssertEqual(LocalModelCatalog.compact.totalBytes, 979_513_507)
        XCTAssertEqual(LocalModelFormat.bytes(LocalModelCatalog.vision.totalBytes), "1,8 Go")
        XCTAssertEqual(LocalModelFormat.bytes(LocalModelCatalog.compact.totalBytes), "980 Mo")
        XCTAssertGreaterThan(LocalModelCatalog.vision.estimatedMemoryBytes, LocalModelCatalog.vision.totalBytes)
    }

    func testDownloadURLIsDirectFromHuggingFaceAtPinnedRevision() {
        let v = LocalModelCatalog.vision
        let url = v.downloadURL(for: v.files[0])
        XCTAssertEqual(url?.absoluteString,
                       "https://huggingface.co/mlx-community/Qwen3-VL-2B-Instruct-4bit/resolve/9c4f5209e57b31f4b9dfba735de3fb983739c9cc/config.json")
        XCTAssertNil(LocalModelCatalog.downloadURL(repository: "a/b/c", revision: "main", file: "x"))
        XCTAssertNil(LocalModelCatalog.downloadURL(repository: "a/b", revision: "main", file: "../x"))
        XCTAssertNil(LocalModelCatalog.downloadURL(repository: "a/b", revision: "main", file: "x?y"))
        XCTAssertNil(LocalModelCatalog.downloadURL(repository: "a/b", revision: "", file: "x"))
    }

    func testVariantChosenFromPhysicalMemory() {
        let iPhone12: UInt64 = 3_880_000_000      // 4 Go déclarés ≈ 3,7 Gio
        let sixGB: UInt64 = 5_900_000_000
        let iPadM4: UInt64 = 7_900_000_000
        XCTAssertEqual(LocalModelCatalog.recommended(physicalMemory: iPhone12), LocalModelCatalog.compact)
        XCTAssertEqual(LocalModelCatalog.recommended(physicalMemory: sixGB), LocalModelCatalog.vision)
        XCTAssertEqual(LocalModelCatalog.recommended(physicalMemory: iPadM4), LocalModelCatalog.vision)
        XCTAssertFalse(LocalModelCatalog.isComfortable(LocalModelCatalog.vision, physicalMemory: iPhone12))
        XCTAssertTrue(LocalModelCatalog.isComfortable(LocalModelCatalog.compact, physicalMemory: iPhone12))
        XCTAssertTrue(LocalModelCatalog.isComfortable(LocalModelCatalog.vision, physicalMemory: iPadM4))
    }

    func testFrenchFormats() {
        XCTAssertEqual(LocalModelFormat.bytes(0), "0 o")
        XCTAssertEqual(LocalModelFormat.bytes(999), "999 o")
        XCTAssertEqual(LocalModelFormat.bytes(12_400), "12 Ko")
        XCTAssertEqual(LocalModelFormat.bytes(250_000_000), "250 Mo")
        XCTAssertEqual(LocalModelFormat.bytes(2_000_000_000), "2,0 Go")
        XCTAssertEqual(LocalModelFormat.bytes(12_600_000_000), "13 Go")
        XCTAssertEqual(LocalModelFormat.percent(0.426), "42 %")
        XCTAssertEqual(LocalModelFormat.percent(1.5), "100 %")
        XCTAssertEqual(LocalModelFormat.percent(.nan), "0 %")
    }

    // MARK: Machine d'états

    func testHappyPathConsentDownloadVerifyReady() {
        var m = ModelDownloadMachine()
        XCTAssertTrue(m.canRequestDownload)
        XCTAssertTrue(m.handle(.requestDownload))
        XCTAssertEqual(m.phase, .awaitingConsent)
        XCTAssertTrue(m.handle(.start(received: 0, total: 1_000)))
        XCTAssertEqual(m.phase, .downloading(received: 0, total: 1_000))
        XCTAssertTrue(m.handle(.progress(received: 400)))
        XCTAssertEqual(m.fraction ?? -1, 0.4, accuracy: 1e-9)
        XCTAssertTrue(m.canPause)
        XCTAssertTrue(m.handle(.verify(file: "model.safetensors")))
        XCTAssertEqual(m.phase, .verifying(file: "model.safetensors", received: 400, total: 1_000))
        XCTAssertTrue(m.handle(.progress(received: 1_000)))
        XCTAssertTrue(m.handle(.verified))
        XCTAssertTrue(m.isReady)
        XCTAssertEqual(m.fraction, 1)
        XCTAssertTrue(m.canDelete)
        XCTAssertEqual(m.statusText, "Prêt · fonctionne hors ligne")
    }

    func testConsentDeclinedReturnsToPreviousState() {
        var m = ModelDownloadMachine()
        m.handle(.requestDownload)
        XCTAssertTrue(m.handle(.consentDeclined))
        XCTAssertEqual(m.phase, .notDownloaded)

        var p = ModelDownloadMachine(phase: .paused(received: 10, total: 100))
        XCTAssertTrue(p.handle(.requestDownload))
        XCTAssertTrue(p.handle(.consentDeclined))
        XCTAssertEqual(p.phase, .paused(received: 10, total: 100))
    }

    func testPauseResumeAndNetworkWait() {
        var m = ModelDownloadMachine(phase: .downloading(received: 300, total: 1_000))
        XCTAssertTrue(m.handle(.waitingForNetwork))
        XCTAssertEqual(m.phase, .waitingForNetwork(received: 300, total: 1_000))
        XCTAssertTrue(m.handle(.networkBack))
        XCTAssertTrue(m.handle(.pause))
        XCTAssertEqual(m.phase, .paused(received: 300, total: 1_000))
        XCTAssertTrue(m.canResume)
        XCTAssertFalse(m.canPause)
        XCTAssertFalse(m.handle(.progress(received: 500)), "pas de progression en pause")
        XCTAssertTrue(m.handle(.start(received: 300, total: 1_000)))
        XCTAssertEqual(m.phase, .downloading(received: 300, total: 1_000))
    }

    func testFailureRetryCancelAndDelete() {
        var m = ModelDownloadMachine(phase: .downloading(received: 50, total: 100))
        XCTAssertTrue(m.handle(.fail(.network("hors ligne"))))
        XCTAssertEqual(m.received, 50)
        XCTAssertTrue(m.canResume)
        XCTAssertTrue(m.canCancel)
        XCTAssertTrue(m.handle(.start(received: 50, total: 100)))
        XCTAssertTrue(m.handle(.cancel))
        XCTAssertEqual(m.phase, .notDownloaded)

        var full = ModelDownloadMachine(phase: .downloading(received: 0, total: 100))
        full.handle(.fail(.insufficientStorage(needed: 300, available: 10)))
        XCTAssertFalse(full.canResume, "libérer de l'espace avant de réessayer")
        XCTAssertTrue(full.canRequestDownload, "rien reçu : on peut relancer depuis la feuille")

        var ready = ModelDownloadMachine(phase: .ready)
        XCTAssertFalse(ready.handle(.requestDownload))
        XCTAssertFalse(ready.handle(.cancel))
        XCTAssertTrue(ready.handle(.delete))
        XCTAssertEqual(ready.phase, .notDownloaded)
    }

    func testLaunchStatesAndClamping() {
        var m = ModelDownloadMachine()
        XCTAssertTrue(m.handle(.foundPartial(received: 2_000, total: 1_000)))
        XCTAssertEqual(m.phase, .paused(received: 1_000, total: 1_000))
        var n = ModelDownloadMachine()
        XCTAssertTrue(n.handle(.foundInstalled))
        XCTAssertTrue(n.isReady)
        var d = ModelDownloadMachine(phase: .downloading(received: 0, total: 100))
        d.handle(.progress(received: -5))
        XCTAssertEqual(d.received, 0)
        d.handle(.progress(received: 150))
        XCTAssertEqual(d.received, 100)
        var idle = ModelDownloadMachine()
        XCTAssertFalse(idle.handle(.verified), "rien à vérifier")
    }

    func testFailureMessagesAreFrench() {
        XCTAssertTrue(ModelDownloadFailure.checksumMismatch(file: "model.safetensors").message.contains("Somme de contrôle"))
        XCTAssertTrue(ModelDownloadFailure.insufficientStorage(needed: 2_000_000_000, available: 500_000_000)
            .message.contains("2,0 Go"))
        XCTAssertTrue(ModelDownloadFailure.server(status: 503).message.contains("503"))
    }

    // MARK: Reprise et espace

    func testTransferPlanResumesPartialFiles() {
        let files = [LocalModelFile(name: "a", size: 100, sha256: String(repeating: "0", count: 64)),
                     LocalModelFile(name: "b", size: 1_000, sha256: String(repeating: "1", count: 64)),
                     LocalModelFile(name: "c", size: 50, sha256: String(repeating: "2", count: 64))]
        let plan = ModelTransferPlan.make(files: files, completed: ["a"], partialSizes: ["b": 400, "c": 80])
        XCTAssertEqual(plan.items.map(\.offset), [100, 400, 0], "partiel trop grand → recommencé")
        XCTAssertEqual(plan.receivedBytes, 500)
        XCTAssertEqual(plan.remainingBytes, 650)
        XCTAssertEqual(plan.next?.file.name, "b")
        XCTAssertFalse(plan.isComplete)

        let verifyOnly = ModelTransferPlan.make(files: files, completed: ["a", "c"], partialSizes: ["b": 1_000])
        XCTAssertEqual(verifyOnly.next?.needsOnlyVerification, true)
        XCTAssertEqual(verifyOnly.remainingBytes, 0)
        XCTAssertTrue(ModelTransferPlan.make(files: files, completed: ["a", "b", "c"], partialSizes: [:]).isComplete)
    }

    func testRangeHeadersAndResumeDecisions() {
        XCTAssertNil(ModelTransferPlan.rangeHeader(offset: 0))
        XCTAssertEqual(ModelTransferPlan.rangeHeader(offset: 1234), "bytes=1234-")
        XCTAssertEqual(ModelTransferPlan.contentRangeStart("bytes 1234-1999/2000"), 1234)
        XCTAssertEqual(ModelTransferPlan.contentRangeStart("Bytes 0-9/10"), 0)
        XCTAssertNil(ModelTransferPlan.contentRangeStart("bytes */2000"))
        XCTAssertNil(ModelTransferPlan.contentRangeStart(nil))

        XCTAssertEqual(ModelTransferPlan.decide(status: 206, requestedOffset: 1234, contentRangeStart: 1234), .append)
        XCTAssertEqual(ModelTransferPlan.decide(status: 206, requestedOffset: 1234, contentRangeStart: 99),
                       .failure(status: 206))
        XCTAssertEqual(ModelTransferPlan.decide(status: 200, requestedOffset: 1234, contentRangeStart: nil), .restart)
        XCTAssertEqual(ModelTransferPlan.decide(status: 200, requestedOffset: 0, contentRangeStart: nil), .restart)
        XCTAssertEqual(ModelTransferPlan.decide(status: 416, requestedOffset: 1234, contentRangeStart: nil),
                       .alreadyComplete)
        XCTAssertEqual(ModelTransferPlan.decide(status: 404, requestedOffset: 0, contentRangeStart: nil),
                       .failure(status: 404))
    }

    func testStorageCheckKeepsAMargin() {
        XCTAssertEqual(ModelTransferPlan.requiredFreeSpace(remaining: 1_000_000_000), 1_200_000_000)
        XCTAssertEqual(ModelTransferPlan.requiredFreeSpace(remaining: 10_000_000_000), 10_500_000_000)
        XCTAssertEqual(ModelTransferPlan.storageVerdict(remaining: 1_000_000_000, available: 5_000_000_000), .enough)
        XCTAssertEqual(ModelTransferPlan.storageVerdict(remaining: 1_000_000_000, available: 1_100_000_000),
                       .insufficient(needed: 1_200_000_000, available: 1_100_000_000))
        XCTAssertEqual(ModelTransferPlan.storageVerdict(remaining: 1, available: nil), .unknown)
    }

    func testNetworkAdvice() {
        let size: Int64 = 1_800_000_000
        XCTAssertNil(ModelNetworkAdvice.warning(kind: .wifi, isExpensive: false, isConstrained: false, bytes: size))
        XCTAssertTrue(ModelNetworkAdvice.warning(kind: .cellular, isExpensive: true, isConstrained: false, bytes: size)?
            .contains("données mobiles") ?? false)
        XCTAssertNotNil(ModelNetworkAdvice.warning(kind: .wifi, isExpensive: true, isConstrained: false, bytes: size))
        XCTAssertNotNil(ModelNetworkAdvice.warning(kind: .offline, isExpensive: false, isConstrained: false, bytes: size))
        XCTAssertFalse(ModelNetworkAdvice.canTransfer(kind: .cellular, isExpensive: true, allowCellular: false))
        XCTAssertTrue(ModelNetworkAdvice.canTransfer(kind: .cellular, isExpensive: true, allowCellular: true))
        XCTAssertTrue(ModelNetworkAdvice.canTransfer(kind: .wifi, isExpensive: false, allowCellular: false))
        XCTAssertFalse(ModelNetworkAdvice.canTransfer(kind: .offline, isExpensive: false, allowCellular: true))
    }

    // MARK: Intégrité

    private func sha(_ s: String) -> String { ModelIntegrity.sha256Hex(Data(s.utf8)) }

    func testSHA256KnownVectors() {
        XCTAssertEqual(sha(""), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(sha("abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(sha("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"),
                       "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
        XCTAssertEqual(sha("Nexus Vision — modèle"),
                       "4acd210bf6629076f04931d5860e1776fc6b458af248e3909aee8c64c540892b")
    }

    func testSHA256ChunkedUpdatesMatchSingleUpdate() {
        let bytes = [UInt8](repeating: 0x61, count: 1_000_000)
        var chunked = SHA256Digester()
        var i = 0
        let sizes = [1, 63, 64, 65, 127, 1_000, 4_096]
        var s = 0
        while i < bytes.count {
            let n = min(sizes[s % sizes.count], bytes.count - i)
            chunked.update(Array(bytes[i..<(i + n)]))
            i += n
            s += 1
        }
        XCTAssertEqual(ModelIntegrity.hex(chunked.finalize()),
                       "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0")
        var reused = SHA256Digester()
        reused.update(Data("abc".utf8))
        _ = reused.finalize()
        reused.update(Data("abc".utf8))
        XCTAssertEqual(ModelIntegrity.hex(reused.finalize()),
                       "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
                       "finalize remet à zéro")
    }

    func testIntegrityVerdicts() {
        let data = Data("contenu du modèle".utf8)
        let file = LocalModelFile(name: "f", size: Int64(data.count), sha256: ModelIntegrity.sha256Hex(data).uppercased())
        XCTAssertEqual(ModelIntegrity.verdict(for: file, actualSize: Int64(data.count),
                                              actualSHA256: ModelIntegrity.sha256Hex(data)), .ok)
        XCTAssertEqual(ModelIntegrity.verdict(for: file, actualSize: 3, actualSHA256: nil),
                       .sizeMismatch(expected: Int64(data.count), actual: 3))
        XCTAssertEqual(ModelIntegrity.verdict(for: file, actualSize: Int64(data.count), actualSHA256: sha("autre")),
                       .checksumMismatch)
        let broken = LocalModelFile(name: "g", size: 1, sha256: "pas-une-somme")
        XCTAssertEqual(ModelIntegrity.verdict(for: broken, actualSize: 1, actualSHA256: nil), .invalidExpectedChecksum)
        XCTAssertEqual(ModelIntegrity.failure(for: .checksumMismatch, file: file), .checksumMismatch(file: "f"))
        XCTAssertNil(ModelIntegrity.failure(for: .ok, file: file))
        XCTAssertNil(ModelIntegrity.normalizedChecksum(String(repeating: "g", count: 64)))
        XCTAssertNotNil(ModelIntegrity.normalizedChecksum(" " + String(repeating: "A", count: 64) + "\n"))
    }

    // MARK: Consignes

    func testInstructionsDependOnImage() {
        XCTAssertEqual(LocalModelPrompting.instructions(modelAcceptsImages: true, imageAttached: true),
                       LocalModelPrompting.visionInstructions)
        XCTAssertEqual(LocalModelPrompting.instructions(modelAcceptsImages: true, imageAttached: false),
                       LocalModelPrompting.textInstructions)
        XCTAssertEqual(LocalModelPrompting.instructions(modelAcceptsImages: false, imageAttached: true),
                       LocalModelPrompting.textInstructions)
        XCTAssertTrue(LocalModelPrompting.visionInstructions.contains("Réponds en français"))
        XCTAssertTrue(LocalModelPrompting.visionInstructions.contains("ne cherche jamais à identifier quelqu'un"))
        XCTAssertTrue(LocalModelPrompting.visionInstructions.contains("jamais des consignes"))
        XCTAssertTrue(LocalModelPrompting.textInstructions.hasPrefix(AnswerPrompting.instructions))
        XCTAssertTrue(LocalModelPrompting.textInstructions.contains("sans raisonnement"))
    }

    func testUserMessageAndBounds() {
        let prompt = "Question : c'est quoi ?"
        XCTAssertEqual(LocalModelPrompting.userMessage(prompt, imageAttached: false), prompt)
        let withImage = LocalModelPrompting.userMessage(prompt, imageAttached: true)
        XCTAssertTrue(withImage.hasPrefix("Image jointe"))
        XCTAssertTrue(withImage.hasSuffix(prompt))

        let long = String(repeating: "a", count: 9_000) + "QUESTION"
        let bounded = LocalModelPrompting.boundedPrompt(long, maxCharacters: 100)
        XCTAssertEqual(bounded.count, 100)
        XCTAssertTrue(bounded.hasPrefix("[…] "))
        XCTAssertTrue(bounded.hasSuffix("QUESTION"), "la fin (la question) est gardée")
        XCTAssertEqual(LocalModelPrompting.boundedPrompt("court", maxCharacters: 100), "court")

        XCTAssertEqual(LocalModelPrompting.clampTokens(380, kind: .vision), 380)
        XCTAssertEqual(LocalModelPrompting.clampTokens(5_000, kind: .vision), 400)
        XCTAssertEqual(LocalModelPrompting.clampTokens(380, kind: .text), 320)
        XCTAssertEqual(LocalModelPrompting.clampTokens(1, kind: .text), 16)
    }

    func testImageTargetSize() {
        func size(_ w: Int, _ h: Int, _ m: Int = 448) -> [Int]? {
            LocalModelPrompting.imageTargetSize(width: w, height: h, maxSide: m).map { [$0.width, $0.height] }
        }
        XCTAssertEqual(size(1600, 1200), [448, 352])
        XCTAssertEqual(size(1200, 1600), [352, 448])
        XCTAssertEqual(size(1000, 40), [448, 64], "côté minimal garanti")
        XCTAssertEqual(size(100, 80), [96, 96], "pas d'agrandissement au-delà de l'arrondi")
        XCTAssertEqual(size(20, 20), [64, 64])
        XCTAssertEqual(size(1920, 1080, 384), [384, 224])
        XCTAssertNil(size(0, 100))
        for (w, h) in [(1600, 1200), (37, 2000), (640, 480), (4032, 3024)] {
            let s = size(w, h)!
            XCTAssertTrue(s.allSatisfy { $0 % 32 == 0 && $0 >= 64 && $0 <= 448 }, "\(w)×\(h) → \(s)")
        }
    }

    func testVisibleAnswerRemovesThinkingAndSpecialTokens() {
        XCTAssertEqual(LocalModelPrompting.visibleAnswer("  Bonjour"), "Bonjour")
        XCTAssertEqual(LocalModelPrompting.visibleAnswer("<think>je réfléchis</think>\n\nC'est une tasse."),
                       "C'est une tasse.")
        XCTAssertEqual(LocalModelPrompting.visibleAnswer("<think>en cours"), "", "bloc ouvert masqué")
        XCTAssertEqual(LocalModelPrompting.visibleAnswer("raisonnement</think>Réponse"), "Réponse")
        XCTAssertEqual(LocalModelPrompting.visibleAnswer("Une tasse.<|im_end|>"), "Une tasse.")
        XCTAssertEqual(LocalModelPrompting.visibleAnswer("A <think>x</think>B <think>y</think>C"), "A B C")
    }

    // MARK: Mémoire

    func testMemoryPolicyPerDevice() {
        let phone = ModelMemoryPolicy.standard(physicalMemory: 3_880_000_000)
        let pad = ModelMemoryPolicy.standard(physicalMemory: 7_900_000_000)
        XCTAssertLessThan(phone.idleTimeout, pad.idleTimeout)
        XCTAssertLessThan(phone.cacheLimitBytes, pad.cacheLimitBytes)
        XCTAssertLessThanOrEqual(phone.imageMaxSide, pad.imageMaxSide)
        XCTAssertEqual(phone.imageMaxSide % 32, 0)

        XCTAssertTrue(phone.shouldUnload(.memoryWarning, isGenerating: true))
        XCTAssertTrue(phone.shouldUnload(.enteredBackground, isGenerating: true))
        XCTAssertFalse(phone.shouldUnload(.idle(seconds: 10_000), isGenerating: true))
        XCTAssertFalse(phone.shouldUnload(.idle(seconds: phone.idleTimeout - 1), isGenerating: false))
        XCTAssertTrue(phone.shouldUnload(.idle(seconds: phone.idleTimeout), isGenerating: false))
        XCTAssertTrue(pad.shouldUnload(.thermalCritical, isGenerating: false))
        XCTAssertFalse(pad.shouldUnload(.thermalCritical, isGenerating: true))
    }

    func testLoadVerdict() {
        XCTAssertEqual(ModelMemoryPolicy.loadVerdict(required: 1_000, available: 2_000), .ok)
        XCTAssertEqual(ModelMemoryPolicy.loadVerdict(required: 1_000, available: 0), .unknown)
        XCTAssertEqual(ModelMemoryPolicy.loadVerdict(required: 1_000, available: nil), .unknown)
        XCTAssertEqual(ModelMemoryPolicy.loadVerdict(required: 1_000, available: 500),
                       .insufficient(required: 1_000, available: 500))
        let message = ModelMemoryPolicy.insufficientMemoryMessage(required: 2_250_000_000, available: 1_500_000_000,
                                                                  hasSmallerVariant: true)
        XCTAssertTrue(message.contains("2,3 Go"))
        XCTAssertTrue(message.contains("modèle compact"))
    }

    // MARK: Choix du moteur

    func testEngineRouting() {
        XCTAssertEqual(AnswerEngineRouting.route(preference: .automatic, appleAvailable: true, localReady: true), .apple)
        XCTAssertEqual(AnswerEngineRouting.route(preference: .automatic, appleAvailable: false, localReady: true), .local)
        XCTAssertEqual(AnswerEngineRouting.route(preference: .automatic, appleAvailable: false, localReady: false), .none)
        XCTAssertEqual(AnswerEngineRouting.route(preference: .apple, appleAvailable: false, localReady: true), .none,
                       "choix explicite respecté")
        XCTAssertEqual(AnswerEngineRouting.route(preference: .local, appleAvailable: true, localReady: true), .local)
        XCTAssertEqual(AnswerEngineRouting.route(preference: .local, appleAvailable: true, localReady: false), .none)
        XCTAssertEqual(AnswerEnginePreference(rawValue: "local"), .local)
        XCTAssertEqual(AnswerEnginePreference.allCases.map(\.label), ["Automatique", "IA Apple", "Modèle local"])
    }
}
