import AppIntents
import Foundation
import HermesBotUI
import Testing
import UIKit
@testable import Hermes_Bot

@MainActor
struct PortraitTests {
    #if HERMIE_CUSTOM_CONTROL_SYMBOLS
    @Test func everyControlHasAnOpenAndTalkSymbol() throws {
        let plugIns = try #require(Bundle.main.builtInPlugInsURL)
        let widget = try #require(Bundle(url: plugIns.appending(path: "HermieActivityWidget.appex")))
        for shape in AvatarShape.allCases {
            for action in ["Talk", "Open"] {
                let name = "\(action)-\(shape.rawValue)"
                let icon = try #require(UIImage(named: name, in: widget, with: nil))
                #expect(icon.isSymbolImage)
            }
        }
    }
    #endif

    @Test func oldDirectoriesStillResolveWithoutArtwork() throws {
        let legacy = Data(#"{"id":"token","name":"Trips","group":false}"#.utf8)
        let bot = try JSONDecoder().decode(ControlDestination.self, from: legacy)
        #expect(bot.faces == nil)
        #expect(FavoriteBot.resolve(["token"], in: [bot]) == [bot])
        #expect(FavoriteBot(bot).portrait == nil)
    }

    @Test func unfamiliarStylesKeepTheDirectoryAndCountsUsable() throws {
        let data = Data("""
        [{"id":"a","name":"Trips","group":false,"faces":[{"shape":"future","color":"ink"}]},
         {"id":"b","name":"Garden","group":false,"faces":[{"shape":"flower","color":"green"}]}]
        """.utf8)
        let rows = try JSONDecoder().decode([ControlDestination].self, from: data)
        #expect(rows.map(\.id) == ["a", "b"])
        #expect(rows[0].faces == nil)
        #expect(rows[1].faces?.first?.shape == .flower)
        let counts = Data(#"{"decisions":1,"updates":2,"working":3,"lead":{"shape":"wedge","color":"future"}}"#.utf8)
        let decoded = try JSONDecoder().decode(CatchUpCounts.self, from: counts)
        #expect(decoded == CatchUpCounts(decisions: 1, updates: 2, working: 3))
        let missingID = Data(#"{"name":"Trips","group":false}"#.utf8)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(ControlDestination.self, from: missingID) }
    }

    @Test func onlyStylesAreSharedAndRenamingOrRepaintingKeepsTheSameControl() throws {
        let token = UUID()
        let look = AvatarLook(shape: .flower, color: .green)
        let bot = ShareRecipient(id: "private", name: "Test", faces: [.main, look])
        let group = ShareRecipient(id: "group:private", name: "Club", faces: [look, .main, look])
        let directory = ShareDirectory(scope: UUID(), recipients: [bot, group], picturePending: false, conversations: [bot.id: token])
        let one = try #require(directory.control(for: bot))
        let pair = try #require(directory.control(for: group))
        #expect(one.faces == [.main])
        #expect(pair.faces == [look, .main])
        let new = ShareRecipient(id: bot.id, name: "Garden", faces: [look])
        let changed = try #require(directory.control(for: new))
        #expect(changed.id == one.id)
        #expect(changed != one)
        let prepared = changed.forPicker()
        #expect(prepared.portrait != nil)
        let data = try JSONEncoder().encode(prepared)
        let fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(fields.keys) == ["id", "name", "group", "faces"])
        #expect(fields["faces"] as? [[String: String]] == [["shape": "flower", "color": "green"]])
        for faces in [one.faces, pair.faces] {
            let png = try #require(PickerPortrait.png(faces))
            let image = try #require(UIImage(data: png))
            #expect(image.size == CGSize(width: 96, height: 96))
        }
    }

    @Test func catchUpFaceExpiresWithCountsAndHasNoIdentifier() throws {
        let counts = CatchUpCounts(decisions: 1, updates: 2, working: 0, lead: .init(shape: .wedge, color: .orange))
        let now = Date.now
        let data = try JSONEncoder().encode(CatchUpCounts.Snapshot(counts, now: now))
        let fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let body = try #require(fields["counts"] as? [String: Any])
        #expect(Set(body.keys) == ["decisions", "updates", "working", "lead"])
        #expect(body["lead"] as? [String: String] == ["shape": "wedge", "color": "orange"])
        #expect(CatchUpCounts.Snapshot.current(data, now: now)?.counts == counts)
        #expect(CatchUpCounts.Snapshot.current(data, now: now.addingTimeInterval(1800)) == nil)
    }
}
