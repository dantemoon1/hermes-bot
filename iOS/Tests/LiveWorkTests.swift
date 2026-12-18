import Foundation
import HermesBotCore
import HermesBotUI
import HermesKit
import Testing
import UIKit
@testable import Hermes_Bot

@MainActor
struct LiveWorkTests {
    @Test func widgetAndPrivateURLArePackaged() throws {
        let info = try #require(Bundle.main.infoDictionary)
        #expect(info["NSSupportsLiveActivities"] as? Bool == true)
        let types = try #require(info["CFBundleURLTypes"] as? [[String: Any]])
        #expect(types.contains { ($0["CFBundleURLSchemes"] as? [String]) == ["hermie-work"] })
        let plugins = try #require(Bundle.main.builtInPlugInsURL)
        let widget = try #require(Bundle(url: plugins.appending(path: "HermieActivityWidget.appex")))
        let ext = try #require(widget.infoDictionary?["NSExtension"] as? [String: Any])
        #expect(ext["NSExtensionPointIdentifier"] as? String == "com.apple.widgetkit-extension")
        #expect(widget.url(forResource: "Assets", withExtension: "car") != nil)
    }

    @Test func relayChangesNeedOnlyOnePublicField() throws {
        for phase in ["working", "waiting", "finished", "failed", "stopped"] {
            let json = Data("{\"phase\":\"\(phase)\"}".utf8)
            let change = try JSONDecoder().decode(HermieActivity.ContentState.self, from: json)
            #expect(change.phase.rawValue == phase)
            #expect(try JSONEncoder().encode(change) == json)
        }
    }

    @Test func activityLinksAreOpaqueAndBoundToOneGatewayAndTimeWindow() throws {
        let now = Date()
        let route = WorkRoute(id: UUID(), gateway: WorkRoute.scope("one"), target: .bot("private-name"), began: now)
        let restored = try JSONDecoder().decode(WorkRoute.self, from: JSONEncoder().encode(route))
        let attributes = HermieActivity(route: route.id, started: now, team: false)
        let url = attributes.url
        #expect(!url.absoluteString.contains("private-name"))
        #expect(!String(decoding: try JSONEncoder().encode(attributes), as: UTF8.self).contains("private-name"))
        #expect(restored.matches(url, gateway: "one", now: now))
        #expect(!restored.matches(url, gateway: "two", now: now))
        #expect(!restored.matches(url.appending(path: "answer"), gateway: "one", now: now))
        #expect(!restored.matches(url, gateway: "one", now: now + 43200))
    }

    /// The same install reached on LAN, then on Tailscale (even after a cold launch there), keeps
    /// one scope: every activity stays, and a tap on one started on LAN still opens its chat.
    @Test func activitiesFollowTheInstallNotTheAddress() throws {
        let install = "install-scope"
        let lan = try #require(WorkScope.resolve(found: install, kept: nil, load: 1, connection: 1, address: "192.168.1.20:8642"))
        let route = WorkRoute(id: UUID(), gateway: WorkRoute.scope(lan.key), target: .bot("garden"), began: .now)
        let url = HermieActivity(route: route.id, started: route.began, team: false).url
        // A failover within the load, where the new connection cannot say yet: kept.
        let failover = try #require(WorkScope.resolve(found: nil, kept: lan, load: 1, connection: 2, address: "100.64.0.7:8642"))
        #expect(failover.key == lan.key && failover.proven)
        // A cold launch on Tailscale: a new load that proves the same install.
        let tailscale = try #require(WorkScope.resolve(found: install, kept: nil, load: 1, connection: 1, address: "100.64.0.7:8642"))
        let restored = try JSONDecoder().decode(WorkRoute.self, from: JSONEncoder().encode(route))
        #expect(restored.matches(url, gateway: tailscale.key, now: .now))
        #expect(!restored.matches(url, gateway: "another-install", now: .now))
        // A gateway too old to give a scope goes by its address, and a new load never inherits
        // an earlier one's.
        let legacy = WorkScope.resolve(found: nil, kept: lan, load: 2, connection: 3, address: "192.168.1.20:8642")
        #expect(legacy?.key == "192.168.1.20:8642" && legacy?.proven == false)
        #expect(WorkScope.resolve(found: nil, kept: nil, load: 1, connection: 1, address: nil) == nil)
        // Only the connection it was resolved for uses it; another waits, ending nothing.
        #expect(lan.current(load: 1, connection: 1) == install)
        #expect(lan.current(load: 1, connection: 2) == nil)
    }

    @Test func aTrackingHoldIsEndedExactlyOnce() {
        var begun: [String] = [], ended: [UIBackgroundTaskIdentifier] = []
        var expiries: [@MainActor @Sendable () -> Void] = []
        var next = 0
        let holds = TrackHold(hooks: .init(
            begin: { name, expired in
                begun.append(name)
                expiries.append(expired)
                next += 1
                return UIBackgroundTaskIdentifier(rawValue: next)
            },
            end: { ended.append($0) }))
        holds.hold("a")
        holds.hold("a")
        #expect(begun == [TrackHold.name] && holds.isHolding)
        holds.release("a")
        holds.release("a")
        #expect(ended == [UIBackgroundTaskIdentifier(rawValue: 1)] && !holds.isHolding)
        // iOS's expiry ends it, and the token arriving afterwards ends nothing more.
        holds.hold("b")
        expiries.last?()
        holds.release("b")
        #expect(ended == [UIBackgroundTaskIdentifier(rawValue: 1), UIBackgroundTaskIdentifier(rawValue: 2)])
        // Leaving the gateway ends whatever is held.
        holds.hold("c")
        holds.hold("d")
        holds.releaseAll()
        #expect(ended.count == 4 && !holds.isHolding)
        // A refused hold has nothing to end.
        let refused = TrackHold(hooks: .init(begin: { _, _ in .invalid }, end: { ended.append($0) }))
        refused.hold("e")
        refused.release("e")
        #expect(ended.count == 4 && !refused.isHolding)
    }

    @Test func tappingAnActivityKeepsADecisionForTheSameConversationOnly() {
        let pending = PhoneNotifications.PendingDecision(target: .bot("garden"), request: "r")
        #expect(LiveWorkModel.decision(pending, opening: .bot("garden")) == pending)
        #expect(LiveWorkModel.decision(pending, opening: .bot("trips")) == nil)
        #expect(LiveWorkModel.decision(nil, opening: .bot("garden")) == nil)
    }

    /// Activities from builds before faces, and faces in a style this build does not know, decode.
    @Test func activityFacesAreOptionalAndAnonymous() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let face = AvatarLook(shape: .wedge, color: .orange)
        let plain = HermieActivity(route: UUID(), started: now, team: false)
        let old = try JSONEncoder().encode(plain)
        #expect(!String(decoding: old, as: UTF8.self).contains("look"))
        #expect(try JSONDecoder().decode(HermieActivity.self, from: old).look == nil)
        let faced = HermieActivity(route: plain.route, started: now, team: false, look: face)
        let data = try JSONEncoder().encode(faced)
        let decoded = try JSONDecoder().decode(HermieActivity.self, from: data)
        #expect(decoded.look == face && decoded.route == plain.route)
        var fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(fields.keys) == ["route", "started", "team", "look"])
        fields["look"] = ["shape": "zigzag", "color": "orange"]
        let unfamiliar = try JSONDecoder().decode(HermieActivity.self, from: JSONSerialization.data(withJSONObject: fields))
        #expect(unfamiliar.look == nil && unfamiliar.route == plain.route)
        // A group never shows one member's face.
        #expect(HermieActivity(route: UUID(), started: now, team: true, look: face).look == nil)
        #expect(LiveWorkModel.staleAfter == 60 * 60)
    }

    @Test func onlyTheMatchingDecisionCanReceiveFocus() {
        let pending = PhoneNotifications.PendingDecision(target: .group("weekend"), request: "r")
        let one = GroupApproval(memberID: "a", taskID: "t", generation: 1, requestID: "r", command: "date", description: "")
        let two = GroupApproval(memberID: "b", taskID: "t2", generation: 2, requestID: "r", command: "date", description: "")
        #expect(pending.groupRow(in: "weekend", approvals: [one]) == one.id)
        #expect(pending.groupRow(in: "elsewhere", approvals: [one]) == nil)
        #expect(pending.groupRow(in: "weekend", approvals: [one, two]) == nil)
        #expect(pending.groupRow(in: "weekend", approvals: []) == nil)
        #expect(!pending.matches(.draft()))
        let chat = PhoneNotifications.PendingDecision(target: .chat("previous", root: "first"), request: "r")
        #expect(chat.matches(ChatTarget(RegularChat(id: "first"))))
        #expect(!chat.matches(ChatTarget(RegularChat(id: "another"))))
    }
}
