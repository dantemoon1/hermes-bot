import Testing
@testable import HermesBotUI

@MainActor
struct TypingTests {
    @Test func eachDotPeaksInOrderAndRestsBetweenWaves() {
        for index in 0..<3 {
            let peak = 0.28 + 0.16 * Double(index)
            #expect(TypingDots.lift(index, at: peak) > 0.999)
            #expect(TypingDots.lift(index, at: peak + 1.2) > 0.999)
            #expect(TypingDots.lift(index, at: 1.05) == 0)
            for other in 0..<3 where other != index {
                #expect(TypingDots.lift(other, at: peak) < 0.5)
            }
        }
    }

    @Test func emojiRequiresAKnownToolAndTimeStaysCompact() {
        #expect(WorkStep(tool: "weather").emoji == "🌤️")
        #expect(WorkStep(tool: "calendar").emoji == "📅")
        #expect(WorkStep(tool: "custom_weather").emoji == nil)
        #expect(WorkStep(tool: "terminal").emoji == nil)
        #expect(WorkProgress.elapsed(59) == "59s")
        #expect(WorkProgress.elapsed(74) == "1m 14s")
        #expect(WorkProgress.elapsed(7201) == "2h 0m")
    }
}
