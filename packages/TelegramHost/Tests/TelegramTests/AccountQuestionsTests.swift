@testable import AppWiring
import Foundation
import InputDataUI
import LoomCompiler
import LoomCore
import LoomSignalBridge
import LoomTelegramAPI
import LoomUI
import Postbox
import SwiftSignalKit
import TelegramContext
import TelegramCore
import TelegramEngineBackend
import TelegramHelpers
@testable import TelegramStart
import XCTest

final class AccountQuestionsTests: XCTestCase {
    private static let folder = FileManager.default.temporaryDirectory.appendingPathComponent("telegram-" + UUID().uuidString), window = PortableWindow(size: TelegramStart.size)
    private static var context: StartContext?, libraries: StartLibraries?, account: Disposable?, logger: Logger?, problem = "the account is not open"

    override class func setUp() {
        StartTheme.install { .standart }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let opened = try StartFolder(folder.appendingPathComponent("root"), warn: { _ in })
            let shared = StartAccounts.open(opened, encryption: try XCTUnwrap(opened.encryption), usesTestServers: true), accounts = shared.openAccounts!
            logger = .shared
            let libraries = StartLibraries(shared, window: window), subscriptions = DisposableSet()
            subscriptions.add(accounts.signIns.start(next: { request in
                if let account = request?.account { OfflineAccountSeed.run(folder.path, account: account, accounts: accounts, accountManager: shared.accountManager, folder: folder.path) }
            }))
            subscriptions.add((accounts.states |> deliverOnMainQueue).start(next: { state in
                context = context ?? state.primary.map { StartContext($0, shared: shared, window: window, environment: LoomUIEnvironment { libraries.context() }) }
            }))
            (self.libraries, account) = (libraries, subscriptions)
            accounts.start()
            _ = wait { context != nil }
            let navigation = LoomNavigationHost(LoomScreenHost(frame: .zero), window)
            context?.bindings = AccountContextBindings(rootNavigation: { navigation })
        } catch {
            problem = "\(error)"
        }
    }

    override class func tearDown() {
        LoomModals.closeAll(in: window)
        context?.cleanup()
        account?.dispose()
        (context, libraries, account) = (nil, nil, nil)
        try? FileManager.default.removeItem(at: folder)
    }

    private static func wait(until isReady: () -> Bool) -> Bool {
        let limit = Date(timeIntervalSinceNow: 60)
        while !isReady() {
            guard Date() < limit else { return false }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        }
        return true
    }

    private var pages: [LoomScreenController] { LoomModals.controllers(in: Self.window).compactMap { ($0 as? LoomScreenModal)?.screen } }

    private func entry(_ context: StartContext) -> SuggestedLocalizationEntry? {
        var entry: SuggestedLocalizationEntry??
        let reads = (context.engine.data.get(TelegramEngine.EngineData.Item.Configuration.SuggestedLocalization()) |> deliverOnMainQueue).start(next: { entry = .some($0) })
        defer { reads.dispose() }
        XCTAssertTrue(Self.wait { entry != nil })
        return entry ?? nil
    }

    func testPlaybackAndMediaHistoryFollowThePageThatOwnsThem() throws {
        let context = try XCTUnwrap(Self.context, Self.problem), sources = context.loomUI.context.libraries
        func page(_ library: String, _ source: String, key: String, object: AnyObject) throws -> LoomView {
            let document = try LoomCompiler.compile("import \(library)\nstate data = nil from \(library).\(source)\nRect()", libraries: sources)
            let screen = try LoomScreenController(.binary(document.encoded()), environment: context.loomUI)
            screen.account = context
            _ = screen.hostObject(key) { object }
            addTeardownBlock { _ = screen }
            _ = screen.view
            let view = try XCTUnwrap(screen.loomView)
            view.trust = .app
            return view
        }
        func call(_ page: LoomView) -> LoomCall { LoomCall(origin: page, trust: .app, send: { _, _ in }) }
        func player(_ elapsed: Double) throws -> LoomView {
            let player = LoomResourcePlayback(allowed: { true }, start: { _, update in
                update(.playing(elapsed, 20))
                return {}
            }, dissolve: { _, _, _ in })
            let view = try page("app", "playbackState(\"media\")", key: "playback.media", object: player)
            sources.callAction("app.playMedia", [], call(view))
            return view
        }
        let first = try player(3), second = try player(9)
        XCTAssertEqual(first.runtime.value(of: "data"), ["phase": "playing", "current": .double(3), "duration": .double(20), "time": .null])
        sources.callAction("app.stopMedia", [], call(first))
        XCTAssertEqual(first.runtime.value(of: "data"), ["phase": "finished"])
        XCTAssertEqual(second.runtime.value(of: "data"), ["phase": "playing", "current": .double(9), "duration": .double(20), "time": .null])
        sources.callAction("app.stopMedia", [], call(second))
        XCTAssertEqual(second.runtime.value(of: "data"), ["phase": "finished"])

        var requests: [String] = []
        func history(_ name: String, saved: Bool = false) throws -> LoomView {
            let (backend, _) = context.loomAppData.mediaHistory(peerId: context.account.peerId, saved: saved, observe: { update in
                update(["ready": true, "name": .string(name)])
                return {}
            }, page: { requests.append(name + "." + $0) }, vote: { _, _, _, _ in }, close: { _ in }, reveal: { _, _ in }, search: { _ in })
            return try page(saved ? "peerMediaSavedMessages" : "peerMediaPolls", "state()", key: "mediaHistory", object: backend)
        }
        let saved = try history("saved", saved: true), polls = try history("polls"), other = try history("other")
        XCTAssertEqual(saved.runtime.value(of: "data"), ["ready": true, "name": "saved"])
        XCTAssertEqual(polls.runtime.value(of: "data"), ["ready": true, "name": "polls"])
        XCTAssertEqual(other.runtime.value(of: "data"), ["ready": true, "name": "other"])
        sources.callAction("peerMediaSavedMessages.page", ["older"], call(saved))
        sources.callAction("peerMediaPolls.page", ["newer"], call(polls))
        sources.callAction("peerMediaPolls.page", ["older"], call(other))
        sources.callAction("peerMediaPolls.page", ["older"], call(saved))
        XCTAssertEqual(requests, ["saved.older", "polls.newer", "other.older"])
    }

    func testTheQuestionAboutTheLanguageOpensAndIsNotRepeatedAfterItsAnswer() throws {
        let context = try XCTUnwrap(Self.context, Self.problem), requests = Atomic<[String]>(value: [])
        let ask = {
            askForLanguage(context, system: "ru") { code in
                _ = requests.modify { $0 + [code] }
                return .single(LanguageSuggestion(code: code, languages: [("en", "English"), ("ru", "Русский")].map {
                    LocalizationInfo(languageCode: $0, baseLanguageCode: nil, customPluralizationCode: nil, title: $1, localizedTitle: $1, isOfficial: true, totalStringCount: 1, translatedStringCount: 1, platformUrl: "")
                }, header: "Выберите язык", other: "Другой"))
            }
        }
        let first = ask()
        defer { first.dispose() }
        XCTAssertTrue(Self.wait { !pages.isEmpty })
        let page = try XCTUnwrap(pages.first)
        XCTAssertEqual(page.screenId, "settings.language.suggestion")
        guard case let .record(data) = page.loomView?.runtime.value(of: "data") else { return XCTFail("no data") }
        XCTAssertEqual(data["header"], "Выберите язык")
        XCTAssertEqual(page.loomView?.handle("other"), true)
        XCTAssertTrue(Self.wait { entry(context)?.isSeen == true })

        let second = ask()
        defer { second.dispose() }
        XCTAssertEqual(entry(context)?.languageCode, "ru")
        XCTAssertEqual(requests.with { $0 }, ["ru"])
    }

    func testTheNoticeAboutALimitedAccountComesAtMostEveryFiveMinutesAndOnlyInTheActiveWindow() {
        let window = PortableWindow(size: TelegramStart.size), events = ValuePipe<Void>(), present = LoomToast.presentProvider
        var toasts = 0, isAllowed = true, now: TimeInterval = 1_000
        LoomToast.presentProvider = { _, shown in
            toasts += shown === window ? 1 : 0
            return {}
        }
        let notices = showLimitedAccountNotices(events.signal(), in: window, isAllowed: { isAllowed }, now: { now })
        defer {
            notices.dispose()
            LoomToast.presentProvider = present
        }
        for (time, isActive, isUnlocked, shown) in [(1_000, false, true, 0), (1_001, true, false, 0), (1_002, true, true, 1), (1_301, true, true, 1), (1_302, true, true, 2)] as [(TimeInterval, Bool, Bool, Int)] {
            (now, window.isKeyWindow, isAllowed) = (time, isActive, isUnlocked)
            events.putNext(())
            XCTAssertEqual(toasts, shown, "at \(time)")
        }
    }
}
