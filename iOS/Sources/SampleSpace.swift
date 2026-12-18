import HermesBotUI
import SwiftUI

enum SampleSpace: String, Identifiable, CaseIterable {
    case lisbon = "Lisbon", weather = "Lisbon weather"
    var id: Self { self }
    var owner: SampleCrew.Chat { self == .lisbon ? .trips : .hermie }
}

struct SampleSpaceCard: View {
    let space: SampleSpace
    let crew: SampleCrew
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch space {
            case .lisbon:
                LisbonPostcard()
                Label(crew.stay.summary, systemImage: crew.stay == .confirmed ? "key.fill" : "bed.double.fill")
                    .font(.headline).padding(18)
            case .weather:
                VStack(alignment: .leading, spacing: 12) {
                    Text("Lisbon · Tomorrow").font(.headline)
                    HStack(spacing: 14) {
                        Image(systemName: "sun.max.fill").font(.largeTitle).foregroundStyle(.orange)
                        Text("72°").font(.system(size: 54, weight: .medium, design: .rounded))
                        Spacer()
                        VStack(alignment: .trailing) {
                            Text("Sunny").font(.headline)
                            Text("Low 59°").foregroundStyle(.secondary)
                        }
                    }
                    Text("A good day for the gardens in Sintra.").font(.subheadline)
                }
                .padding(18)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme(scheme).bubble)
        .clipShape(.rect(cornerRadius: 25))
        .multilineTextAlignment(.leading)
    }
}

struct SampleSpaceDetail: View {
    let space: SampleSpace
    @Bindable var crew: SampleCrew
    let open: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var tomorrow = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if space == .lisbon {
                        LisbonPostcard(showArrival: false).clipShape(.rect(cornerRadius: 24))
                        Picker("Day", selection: $tomorrow) {
                            Text("Tonight").tag(false)
                            Text("Tomorrow").tag(true)
                        }.pickerStyle(.segmented)
                        if tomorrow {
                            item("cup.and.saucer", "8:30 AM", "Breakfast at Hotel Alma")
                            item("tram", "10:15 AM", "Rossio to Sintra")
                            item("leaf", "1:00 PM", "Monserrate gardens")
                        } else {
                            item("airplane.arrival", "9:20 PM", "Land in Lisbon")
                            item("bed.double", "Hotel Alma", crew.stay.summary)
                        }
                    } else {
                        SampleSpaceCard(space: space, crew: crew)
                        item("sunrise", "Morning", "63°F · Clear and cool")
                        item("sunset", "Evening", "59°F · Light breeze")
                        Toggle("Morning forecast", isOn: $crew.morningForecast)
                            .tint(Theme(scheme).unread)
                        Text(crew.morningForecast ? "Sample routine · Daily at 7 AM" : "Sample routine · Paused")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Button(action: open) {
                        HStack {
                            BotAvatar(space.owner.face, size: 28)
                            Text("Open \(space.owner.rawValue) chat")
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(.secondary)
                        }
                        .padding(14)
                        .background(Theme(scheme).bubble, in: .rect(cornerRadius: 20))
                    }.buttonStyle(.plain)
                }
                .frame(maxWidth: 520).padding(16).frame(maxWidth: .infinity)
            }
            .background(Theme(scheme).canvas.ignoresSafeArea())
            .navigationTitle("Sample Space")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                }
            }
        }
    }

    private func item(_ symbol: String, _ label: String, _ value: String) -> some View {
        HStack(spacing: 16) {
            Image(systemName: symbol).frame(width: 28)
            VStack(alignment: .leading, spacing: 3) {
                Text(label).foregroundStyle(.secondary).font(.subheadline)
                Text(value).font(.headline)
            }
        }.accessibilityElement(children: .combine)
    }
}

/// A local travel print. The same artwork connects the decision on the roster to its Space.
struct LisbonPostcard: View {
    var showArrival = true
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let dark = scheme == .dark
        VStack(alignment: .leading, spacing: 4) {
            Text("Lisbon").font(.system(.largeTitle, design: .rounded, weight: .bold))
            if showArrival {
                Label("Tonight · 9:20 PM", systemImage: "airplane").font(.subheadline.weight(.medium))
            }
        }
        .foregroundStyle(dark ? .white : Color(hex: 0x242440))
        .padding(.top, 16).padding(.horizontal, 18)
        .padding(.bottom, 116)
        .frame(maxWidth: .infinity, minHeight: 188, alignment: .topLeading)
        .background {
            Canvas { context, size in
                guard size.width > 0 else { return }
                let scale = size.width / 370
                context.translateBy(x: 0, y: size.height - 188)
                context.scaleBy(x: scale, y: 1)
                Self.draw(in: &context, dark: dark, widthScale: scale, extra: size.height - 188)
            }
        }
        .clipped()
    }

    private static func draw(in ctx: inout GraphicsContext, dark: Bool, widthScale: CGFloat, extra: CGFloat) {
        func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> Path {
            Path(CGRect(x: x, y: y, width: w, height: h))
        }
        func line(_ points: [(CGFloat, CGFloat)]) -> Path {
            Path { p in p.addLines(points.map { CGPoint(x: $0.0, y: $0.1) }) }
        }
        let sky: [UInt32] = dark ? [0x292454, 0x775288, 0xFA9576] : [0xFFDBAA, 0xFFE6C7, 0xFFB583]
        ctx.fill(rect(0, -extra, 370, 188 + extra), with: .linearGradient(Gradient(colors: sky.map(Color.init(hex:))),
                 startPoint: .zero, endPoint: CGPoint(x: 0, y: 135)))
        ctx.fill(Path(ellipseIn: CGRect(x: 289 - 30 / widthScale, y: 32, width: 60 / widthScale, height: 60)), with: .color(Color(hex: 0xFFF3CB)))
        let far = Color(hex: dark ? 0x705076 : 0xDB8881)
        ctx.fill(line([(0,121),(73,106),(106,107),(149,101),(190,110),(245,99),(305,95),(370,75),(370,140),(0,140)]), with: .color(far))
        ctx.fill(line([(0,98),(80,109),(132,121),(211,113),(240,118),(314,108),(370,91),(370,140),(0,140)]),
                 with: .color(Color(hex: dark ? 0x463960 : 0xA06070)))
        ctx.fill(rect(0, 129, 370, 60), with: .color(Color(hex: dark ? 0x55528A : 0x6F9CA9)))
        for i in 0..<13 {
            let width = CGFloat((i * 17) % 30 + 9)
            ctx.fill(rect(285 - width / 2 + CGFloat(i % 3 * 4), 131 + CGFloat(i * 4), width, 1.6),
                     with: .color(Color(hex: 0xFFE0A0).opacity(0.85 - Double(i) * 0.04)))
        }
        let bridge = Color(hex: dark ? 0x372345 : 0xA43839)
        ctx.fill(rect(115, 103, 255, 3), with: .color(bridge))
        for x: CGFloat in [207, 340] {
            for offset: CGFloat in [-3, 2] {
                ctx.fill(rect(x + offset, 65, 2, 72), with: .color(bridge))
            }
            for y: CGFloat in [68, 80, 92, 112, 125] {
                ctx.fill(rect(x - 2, y, 5, 2), with: .color(bridge))
            }
        }
        for start: CGFloat in [74, 207, 340] {
            var cable = Path()
            let first = start == 74 ? 55 : 0
            for i in first...133 {
                let t = CGFloat(i) / 133
                let y = 66 + 122 * t * (1 - t)
                let x = start + CGFloat(i)
                if i == first { cable.move(to: CGPoint(x: x, y: y)) }
                else { cable.addLine(to: CGPoint(x: x, y: y)) }
                if i % 7 == 0 { ctx.fill(rect(x, y, 0.7, 103 - y), with: .color(bridge.opacity(0.65))) }
            }
            ctx.stroke(cable, with: .color(bridge), lineWidth: 1.45)
        }
        let walls: [UInt32] = dark ? [0x55476B, 0x76516B, 0x342E54, 0x935D72] : [0xFFE6BC, 0xFFA076, 0xF47756, 0xFFD393]
        for (i, house) in [(0,93,32),(32,105,36),(68,95,23),(91,111,27),(118,104,38),(156,119,32),(188,131,36),(224,143,30),
                          (0,131,42),(42,121,31),(73,144,43),(116,137,28),(144,154,40),(184,168,31),(215,178,53)].enumerated() {
            let x = CGFloat(house.0), y = CGFloat(house.1), w = CGFloat(house.2)
            ctx.fill(rect(x, y, w, 95), with: .color(Color(hex: walls[i % 4])))
            ctx.fill(rect(x + w * 0.72, y, w * 0.28, 95), with: .color(Color(hex: 0x412650).opacity(0.24)))
            ctx.fill(line([(x-2,y),(x+5,y-8),(x+w-6,y-8),(x+w+2,y)]),
                     with: .color(Color(hex: dark ? 0x30243F : 0xBE4436)))
            for row in 0..<5 {
                for column in 0..<2 {
                    ctx.fill(rect(x + 4 + CGFloat(column) * w * 0.32, y + 6 + CGFloat(row * 14), 4, 7),
                             with: .color(Color(hex: dark && (i+row+column) % 3 != 0 ? 0xFFC581 : 0x423053)))
                }
            }
        }
        for (x,y): (CGFloat,CGFloat) in [(218,32),(234,24),(243,40)] {
            ctx.stroke(line([(x-5,y),(x,y+2),(x+5,y-1)]), with: .color(Color(hex: dark ? 0xE8BFAE : 0x643851)), lineWidth: 1.4)
        }
    }
}
