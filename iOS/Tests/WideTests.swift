import Foundation
import Testing
@testable import Hermes_Bot

/// How the sidebar gives way to the details pane in the wide layout.
struct WideTests {
    private func sidebar(_ chosen: Wide.Sidebar, _ width: CGFloat, details: Bool = true, rail: Bool = true) -> Wide.Sidebar {
        Wide.sidebar(chosen: chosen, in: width, showsDetails: details, hasRail: rail)
    }

    @Test func staysAsChosenWithNoPane() {
        for chosen in [Wide.Sidebar.open, .rail, .hidden] {
            #expect(sidebar(chosen, 669, details: false) == chosen)
        }
    }

    @Test func staysOpenWhereThereIsRoom() {
        // An iPad on its side, and upright.
        #expect(sidebar(.open, 1210) == .open)
        #expect(sidebar(.open, 940) == .open)
    }

    @Test func givesWayToItsRailThenGoes() {
        // The Duo open on its side, and upright.
        #expect(sidebar(.open, 939) == .rail)
        #expect(sidebar(.open, 669) == .hidden)
        // The chats have no rail.
        #expect(sidebar(.open, 867, rail: false) == .hidden)
    }

    @Test func oneChosenSmallerIsNeverMadeLarger() {
        #expect(sidebar(.rail, 1210) == .rail)
        #expect(sidebar(.hidden, 1210) == .hidden)
    }
}
