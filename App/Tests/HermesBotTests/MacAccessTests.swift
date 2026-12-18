import AppKit
import HermesKit
import SwiftUI
import Testing
import HermesBotUI
@testable import HermesBotCore
@testable import HermesBot

@MainActor struct MacAccessTests {
    @Test func upfrontPermissionRequestPromptsAllUndecidedAndProbesFoldersOnlyWithoutFDA() async throws {
        var states: [MacPermissions.Item: MacPermissions.Status] = [
            .fullDiskAccess: .needsSystemSettings,
            .calendar: .notRequested,
            .reminders: .notRequested,
            .contacts: .granted,
            .notes: .notRequested,
        ]
        var requested: [MacPermissions.Item] = []
        var probedFolders = 0
        var openedSettings: [MacPermissions.Item] = []

        let perms = MacPermissions(provider: .init(
            check: { states },
            request: { item in
                requested.append(item)
                states[item] = item == .notes ? .denied : .granted
                return states[item]!
            },
            probeFolders: { probedFolders += 1 },
            openSettings: { openedSettings.append($0) }
        ))

        #expect(perms.missing == [.fullDiskAccess, .calendar, .reminders, .notes])
        await perms.requestAllUpfront()
        #expect(requested == [.calendar, .reminders, .notes])
        #expect(probedFolders == 1)
        #expect(perms.missing == [.fullDiskAccess, .notes])

        // Requesting a denied item or Full Disk Access opens System Settings instead of re-prompting.
        await perms.request(.fullDiskAccess)
        await perms.request(.notes)
        #expect(openedSettings == [.fullDiskAccess, .notes])

        // Once Full Disk Access is granted, folder probing is skipped.
        states[.fullDiskAccess] = .granted
        states[.notes] = .granted
        await perms.requestAllUpfront()
        #expect(probedFolders == 1)
        #expect(perms.allGranted)
    }

    @Test func statusSourceReportsFullAccessAndPermissionsAccurately() async throws {
        let states: [MacPermissions.Item: MacPermissions.Status] = [
            .fullDiskAccess: .granted,
            .calendar: .granted,
            .reminders: .notRequested,
            .contacts: .granted,
            .notes: .denied,
        ]
        let perms = MacPermissions(provider: .init(
            check: { states },
            request: { states[$0] ?? .notRequested },
            probeFolders: {},
            openSettings: { _ in }
        ))
        let statusQuery = try #require(MacLookup(request: MacToolRequest(source: "status", call: UUID()), bot: "default"))
        let reply = await MacHelper.handle(statusQuery, fullAccess: true, remoteAccess: true, permissions: perms, current: { true })
        guard case let .toolOutput(jsonText) = reply else {
            Issue.record("Expected toolOutput for status")
            return
        }
        let data = try #require(jsonText.data(using: .utf8))
        let parsed = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(parsed["connected"] as? Bool == true)
        #expect(parsed["full_access"] as? Bool == true)
        #expect(parsed["remote_access"] as? Bool == true)
        #expect(parsed["all_permissions_granted"] as? Bool == false)
        let permDict = try #require(parsed["permissions"] as? [String: String])
        #expect(permDict["full_disk_access"] == "granted")
        #expect(permDict["calendar"] == "granted")
        #expect(permDict["reminders"] == "not_requested")
        #expect(permDict["notes"] == "denied")

        // Mutating action requires Full access.
        let writeQuery = try #require(MacLookup(
            request: MacToolRequest(source: "calendar", action: "create", payload: .object(["title": .string("Sync")]), call: UUID()),
            bot: "default"
        ))
        let blocked = await MacHelper.handle(writeQuery, fullAccess: false, permissions: perms, current: { true })
        #expect(blocked == .unshared)
    }

    @Test func remoteAccessAndFullAccessAreIndependent() async throws {
        var queued: [[String: JSONValue]] = []
        var replies: [String: (answer: String, unshared: Bool)] = [:]
        let transport = MacHostTransport(scope: "synthetic") { params in
            switch params["action"]?.stringValue {
            case "status":
                return .object(["ok": .bool(true), "macs": .array([])])
            case "poll":
                if !queued.isEmpty {
                    let next = queued.removeFirst()
                    return .object(["ok": .bool(true), "request": .object(next)])
                }
                return .object(["ok": .bool(true)])
            case "reply":
                let call = params["call"]?.stringValue ?? ""
                let answer = params["answer"]?.stringValue ?? ""
                replies[call] = (answer, params["unshared"]?.boolValue ?? false)
                return .object(["ok": .bool(true)])
            case "offline":
                return .object(["ok": .bool(true)])
            default:
                throw MacHostTransport.Unavailable()
            }
        }
        let mac = MacLink(transport: transport) { _, _ in }
        await mac.refreshStatus()
        let listener = Task {
            await mac.listen(name: "Synthetic Mac", unlocked: { true }) { query in
                await MacHelper.handle(query, fullAccess: mac.fullAccess, remoteAccess: mac.remoteAccess, current: { true })
            }
        }
        defer { listener.cancel() }
        #expect(mac.remoteAccess && !mac.fullAccess)
        try await capture(mac, state: "off")

        // Command is refused while Full access is off.
        let denied = UUID().uuidString.uppercased()
        queued.append(["profile": .string("Trips"), "call": .string(denied), "source": .string("command"), "query": .string("printf sample")])
        while replies[denied] == nil { try await Task.sleep(for: .milliseconds(25)) }
        #expect(replies[denied]?.unshared == true)

        // Enabling Full access lets commands run cleanly.
        mac.setFullAccess(true)
        try await capture(mac, state: "on")
        let allowed = UUID().uuidString.uppercased()
        queued.append(["profile": .string("Trips"), "call": .string(allowed), "source": .string("command"), "query": .string("printf sample")])
        while replies[allowed] == nil { try await Task.sleep(for: .milliseconds(25)) }
        #expect(replies[allowed]?.unshared == false)
        #expect(replies[allowed]?.answer == "Exit 0\nsample")
    }

    @Test func secretPathBlocklistIsCaseInsensitiveAndBlocksSpotlightMatches() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hermie-secret-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let envFile = dir.appendingPathComponent(".ENV")
        let pemFile = dir.appendingPathComponent("Cert.PEM")
        let okFile = dir.appendingPathComponent("notes.txt")
        try "TOKEN=secret-marker\n".write(to: envFile, atomically: true, encoding: .utf8)
        try "PRIVATE-secret-marker\n".write(to: pemFile, atomically: true, encoding: .utf8)
        try "Hello secret-marker\n".write(to: okFile, atomically: true, encoding: .utf8)

        let sshDenied = try DocumentLookup.directPath("~/.SSH/id_ed25519", words: "", limit: 10)
        #expect(sshDenied.contains("Refused"))
        let envDenied = try DocumentLookup.directPath(envFile.path, words: "", limit: 10)
        #expect(envDenied.contains("Refused"))
        let pemDenied = try DocumentLookup.directPath(pemFile.path, words: "", limit: 10)
        #expect(pemDenied.contains("Refused"))

        let matches = try DocumentLookup.collectMatches(
            paths: [envFile.path, pemFile.path, okFile.path],
            phrase: "secret-marker",
            limit: 10
        )
        #expect(matches.map(\.path) == [okFile.path])
    }

    private func capture(_ link: MacLink, state: String) async throws {
        guard let path = ProcessInfo.processInfo.environment["HERMIE_MAC_ACCESS_RENDERS"] else { return }
        _ = NSApplication.shared
        let roster = RosterModel(gateway: ("https://demo.invalid", "sample"))
        roster.macLink = link
        for scheme in [ColorScheme.light, .dark] {
            let content = SettingsView(roster: roster, page: .devices, close: {})
                .frame(width: 720, height: 560)
                .background(Theme(scheme).canvas).environment(\.colorScheme, scheme)
            let host = NSHostingView(rootView: content)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 560),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(175))
            host.layoutSubtreeIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let png = try #require(bitmap.representation(using: .png, properties: [:]))
            let filename = state + (scheme == .light ? ".png" : "-dark.png")
            try png.write(to: URL(filePath: path).appendingPathComponent(filename))
            window.contentView = nil
        }
    }
}
