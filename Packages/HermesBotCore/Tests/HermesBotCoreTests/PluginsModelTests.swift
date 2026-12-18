import Foundation
import HermesKit
import Testing
@testable import HermesBotCore
import PretendGateway

/// Settings → Plugins, against the pretend gateway's plugin list.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct PluginsModelTests {
    /// The pretend gateway is gone for two seconds as it restarts.
    private func open(restartDelays: [Duration] = Array(repeating: .milliseconds(300), count: 12)) async throws -> (Pretend, PluginsModel) {
        let pretend = try await Pretend()
        let client = GatewayClient(endpoint: try #require(GatewayEndpoint(pretend.address)), token: "demo")
        let model = PluginsModel(client: client, restartDelays: restartDelays)
        await model.load()
        return (pretend, model)
    }

    @Test func listsOursFirstThenInstalledThenBuiltIn() async throws {
        let (pretend, model) = try await open()
        defer { withExtendedLifetime(pretend) {} }
        #expect(model.phase == .loaded)
        #expect(model.ours.map(\.name) == ["hermie-device"])
        // Notifications aren't on this gateway.
        #expect(model.missing == [GatewayClient.pushPluginName])
        #expect(model.installed.map(\.name) == ["reader", "shell-helper", "smart-home", "weather"])
        #expect(model.builtIn.map(\.name) == ["image_gen", "memory", "web"])
        let device = try #require(model.ours.first)
        #expect(device.isOn && device.canRemove && device.canUpdate && device.version == "0.8.0")
        #expect(model.installed.first { $0.name == "smart-home" }?.status == .off)
        #expect(model.builtIn.first?.status == .inactive)
        #expect(PluginsModel.title(of: "hermie-device") == "Device access")
        #expect(PluginsModel.title(of: "smart-home") == "Smart home")
        #expect(PluginsModel.title(of: "platforms/photon") == "Photon")
    }

    @Test func turningOnAsksForARestartThatClearsIt() async throws {
        let (pretend, model) = try await open()
        defer { withExtendedLifetime(pretend) {} }
        let home = try #require(model.installed.first { $0.name == "smart-home" })
        await model.set(home, on: true)
        #expect(model.problem == nil)
        #expect(model.installed.first { $0.name == "smart-home" }?.isOn == true)
        #expect(model.needsRestart)
        await model.restart()
        #expect(!model.needsRestart)
        #expect(model.problem == nil)
    }

    @Test func removingTakesItOffTheList() async throws {
        let (pretend, model) = try await open()
        defer { withExtendedLifetime(pretend) {} }
        let weather = try #require(model.installed.first { $0.name == "weather" })
        await model.remove(weather)
        #expect(model.problem == nil)
        #expect(!model.all.contains { $0.name == "weather" })
        // Hermes refuses to remove a built-in one, and says why.
        let web = try #require(model.builtIn.first { $0.name == "web" })
        await model.remove(web)
        #expect(model.problem?.hasPrefix("Couldn't change Web.") == true)
        #expect(model.all.contains { $0.name == "web" })
    }

    @Test func updatingNeedsNoRestartWhenHermesSaysSo() async throws {
        let (pretend, model) = try await open()
        defer { withExtendedLifetime(pretend) {} }
        let device = try #require(model.ours.first)
        await model.update(device)
        #expect(model.problem == nil)
        #expect(!model.needsRestart)
    }

    @Test func anUpdateHermesAsksAboutWaitsForTheAnswer() async throws {
        let (pretend, model) = try await open()
        defer { withExtendedLifetime(pretend) {} }
        // New permissions: listed, and going ahead updates it.
        let weather = try #require(model.installed.first { $0.name == "weather" })
        await model.update(weather)
        #expect(model.problem == nil)
        #expect(model.review?.question == PluginReview(kind: .newPermissions, lines: ["Tools: forecast_alerts"]))
        try await model.answer(#require(model.review), goAhead: true)
        #expect(model.review == nil && model.problem == nil)
        // A caution from the scan: Cancel leaves it as it was, and nothing is asked again.
        let reader = try #require(model.installed.first { $0.name == "reader" })
        await model.update(reader)
        #expect(model.review?.question.kind == .caution)
        #expect(model.review?.question.lines == ["Sends data to an outside address"])
        try await model.answer(#require(model.review), goAhead: false)
        #expect(model.review == nil && model.problem == nil)
        await model.update(reader)
        try await model.answer(#require(model.review), goAhead: true)
        #expect(model.review == nil && model.problem == nil)
        // Refused by the scan: nothing the person says sends it.
        let shell = try #require(model.installed.first { $0.name == "shell-helper" })
        await model.update(shell)
        #expect(model.review?.question.kind == .dangerous)
        #expect(model.review?.question.canGoAhead == false)
        try await model.answer(#require(model.review), goAhead: true)
        #expect(model.review == nil)
    }

    @Test func eachAnswerIsToTheQuestionItWasGivenFor() async throws {
        let (pretend, model) = try await open()
        defer { withExtendedLifetime(pretend) {} }
        let weather = try #require(model.installed.first { $0.name == "weather" })
        let reader = try #require(model.installed.first { $0.name == "reader" })
        await model.update(weather)
        let shown = try #require(model.review)
        // Asked about another while the first is still on screen: it waits its turn.
        await model.update(reader)
        #expect(model.review == shown)
        await model.answer(shown, goAhead: true)
        #expect(model.review?.plugin.name == "reader")
        await model.answer(try #require(model.review), goAhead: false)
        #expect(model.review == nil && model.problem == nil)
    }

    @Test func anAnswerGivenWhileTheListIsReadAgainIsNotTurnedAway() async throws {
        let (pretend, model) = try await open()
        defer { withExtendedLifetime(pretend) {} }
        let weather = try #require(model.installed.first { $0.name == "weather" })
        let asking = Task { await model.update(weather) }
        while model.review == nil { await Task.yield() }
        #expect(!model.busy.contains("weather"))
        await asking.value
    }

    @Test func aRestartThatNeverSaysItIsOverStillOwesOne() async throws {
        let (pretend, model) = try await open(restartDelays: [.milliseconds(50)])
        defer { withExtendedLifetime(pretend) {} }
        let home = try #require(model.installed.first { $0.name == "smart-home" })
        await model.set(home, on: true)
        await model.restart()
        #expect(model.needsRestart)
        #expect(model.problem == "Hermes hasn't finished restarting. Try again in a moment.")
    }

    @Test func aRestartOwedOutlastsSettingsClosing() async throws {
        let pretend = try await Pretend()
        defer { withExtendedLifetime(pretend) {} }
        let roster = RosterModel(gateway: (pretend.address, "demo"))
        await roster.load()
        let first = roster.pluginsModel()
        await first.load()
        let home = try #require(first.installed.first { $0.name == "smart-home" })
        await first.set(home, on: true)
        #expect(first.needsRestart)
        // Settings opened again on the same connection.
        #expect(roster.pluginsModel().needsRestart)
    }

    @Test func aRestartWaitsForAChangeUnderWay() async throws {
        let (pretend, model) = try await open()
        defer { withExtendedLifetime(pretend) {} }
        let home = try #require(model.installed.first { $0.name == "smart-home" })
        let changing = Task { await model.set(home, on: true) }
        while model.busy.isEmpty { await Task.yield() }
        await model.restart()
        #expect(!model.isRestarting)
        await changing.value
        #expect(model.needsRestart)
    }

    @Test func aChangeOnAConnectionNoLongerCurrentIsNotSent() async throws {
        let pretend = try await Pretend()
        let client = GatewayClient(endpoint: try #require(GatewayEndpoint(pretend.address)), token: "demo")
        let model = PluginsModel(client: client, isCurrent: { false })
        await model.load()
        let home = try #require(model.installed.first { $0.name == "smart-home" })
        await model.set(home, on: true)
        await model.load()
        #expect(model.installed.first { $0.name == "smart-home" }?.isOn == false)
    }
}
