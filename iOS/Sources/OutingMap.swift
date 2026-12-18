import HermesBotUI
import MapKit
import SwiftUI

struct PlaceNumber: View {
    let index: Int
    let selected: Bool
    let theme: Theme

    var body: some View {
        Text(String(index + 1))
            .font(.system(size: selected ? 15 : 13, weight: .semibold, design: .rounded))
            .foregroundStyle(selected ? .white : theme.text)
            .frame(width: selected ? 30 : 24, height: selected ? 30 : 24)
            .background(selected ? theme.unread : theme.isDark ? theme.raisedHover : theme.raised, in: Circle())
            .overlay(Circle().stroke(theme.canvas, lineWidth: 1.5))
            .accessibilityHidden(true)
    }
}

struct OutingMap: View {
    let request: OutingRequest
    let places: OutingPlaces
    let theme: Theme
    @State private var expanded = false
    @State private var detail: MKMapItem?

    var body: some View {
        Group {
            if request.sample {
                diagram
            } else {
                streetMap(detail: $detail)
                    .overlay(alignment: .topTrailing) {
                        Button { expanded = true } label: {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(.subheadline.weight(.semibold))
                                .frame(width: 44, height: 44).contentShape(Circle())
                        }
                        .accessibilityLabel("Expand map")
                        .glassEffect(.regular.interactive(), in: Circle())
                        .padding(8)
                    }
            }
        }
        .frame(height: 200)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(theme.bubbleEdge))
        .sensoryFeedback(.selection, trigger: places.selection)
        .sheet(isPresented: $expanded) {
            ExpandedMap(map: self)
        }
        .mapItemDetailSheet(item: $detail)
        address(detail: $detail)
    }

    @ViewBuilder private func address(detail: Binding<MKMapItem?>, onGlass: Bool = false) -> some View {
        let place = places.selected
        let subtitle = onGlass ? theme.text.opacity(0.86) : theme.secondaryText
        let row = HStack(spacing: 10) {
            if places.pins.count > 1 {
                PlaceNumber(index: places.selection, selected: true, theme: theme)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: place.name).font(.headline)
                if !place.address.isEmpty {
                    Text(verbatim: place.address).font(.subheadline).foregroundStyle(subtitle)
                }
            }
            Spacer(minLength: 0)
            if place.detailItem != nil {
                Image(systemName: "chevron.right").font(.footnote.weight(.medium))
                    .foregroundStyle(subtitle)
            }
        }
        .multilineTextAlignment(.leading).frame(minHeight: 44).contentShape(Rectangle())
        if let item = place.detailItem {
            Button { detail.wrappedValue = item } label: { row }
                .buttonStyle(.plain).accessibilityHint("Show place details")
        } else {
            row
        }
    }

    // Each presenter owns its own native place sheet. Only selection is
    // shared, so dismissing the larger map keeps the choice in the chat.
    struct ExpandedMap: View {
        let map: OutingMap
        @State private var detail: MKMapItem?
        @Environment(\.dismiss) private var dismiss
        @State private var camera: MapCameraPosition

        init(map: OutingMap) {
            self.map = map
            _camera = State(initialValue: map.initialPosition)
        }

        var body: some View {
            NavigationStack {
                map.streetMap(camera: $camera, detail: $detail)
                    .safeAreaPadding(.vertical, 32)
                    .safeAreaInset(edge: .bottom) {
                        VStack(spacing: 6) {
                            map.address(detail: $detail, onGlass: true)
                            if case .directions = map.places.action {
                                HStack {
                                    if let time = map.places.selected.travel {
                                        Label(time, systemImage: map.places.mode == .driving ? "car" : "figure.walk").font(.subheadline)
                                    }
                                    Spacer()
                                    Button("Directions") { map.request.choose(map.places) }
                                        .buttonStyle(.glass)
                                }
                            }
                        }
                        .foregroundStyle(map.theme.text)
                        .padding(16)
                        .glassEffect(.regular, in: .rect(cornerRadius: 26))
                        .padding(12)
                    }
                    .navigationTitle(map.places.header)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        if camera.positionedByUser {
                            ToolbarItem(placement: .primaryAction) {
                                Button("Show all places", systemImage: "scope") {
                                    withAnimation { camera = map.initialPosition }
                                }
                            }
                        }
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close", systemImage: "xmark") { dismiss() }
                        }
                    }
            }
            .mapItemDetailSheet(item: $detail)
        }
    }

    private var initialPosition: MapCameraPosition {
        guard places.origin == nil, places.pins.count == 1,
              let point = places.selected.item?.location.coordinate else { return .automatic }
        return .region(MKCoordinateRegion(center: point, latitudinalMeters: 550, longitudinalMeters: 550))
    }

    private func streetMap(camera: Binding<MapCameraPosition>? = nil, detail: Binding<MKMapItem?>) -> some View {
        let expanded = camera != nil
        return Map(position: camera ?? .constant(initialPosition), interactionModes: expanded ? [.pan, .zoom] : []) {
            if let origin = places.origin, let point = origin.item?.location.coordinate {
                Annotation(origin.name, coordinate: point) { dot.accessibilityLabel(origin.name) }
                    .annotationTitles(expanded ? .automatic : .hidden)
            }
            ForEach(places.pins.indices, id: \.self) { index in
                if let item = places.pins[index].item {
                    Annotation(places.pins[index].name, coordinate: item.location.coordinate) {
                        pin(index, detail: detail)
                    }
                    .annotationTitles(expanded ? .automatic : .hidden)
                }
            }
        }
        .mapStyle(.standard(elevation: .flat, pointsOfInterest: .excludingAll))
        .mapControls { }
    }

    private var dot: some View {
        Circle().fill(theme.text).frame(width: 12, height: 12)
            .overlay(Circle().stroke(theme.canvas, lineWidth: 2))
            .background(Circle().fill(theme.text.opacity(0.16)).padding(-6))
    }

    private func pin(_ index: Int, detail: Binding<MKMapItem?>) -> some View {
        let chosen = places.selection == index
        let place = places.pins[index]
        return Button {
            places.selection = index
            detail.wrappedValue = place.detailItem
        } label: {
            Group {
                if places.pins.count > 1 {
                    PlaceNumber(index: index, selected: chosen, theme: theme)
                } else {
                    Image(systemName: "mappin").font(.system(size: 17, weight: .bold))
                        .foregroundStyle(.white).frame(width: 32, height: 32)
                        .background(theme.unread, in: Circle())
                        .overlay(Circle().stroke(theme.canvas, lineWidth: 2))
                }
            }
            .shadow(color: .black.opacity(0.2), radius: 2, y: 1)
            .frame(width: 44, height: 44).contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel([place.name, place.travel ?? "", place.address].filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .accessibilityHint(place.detailItem == nil ? "" : "Show place details")
        .disabled(place.detailItem == nil && places.pins.count == 1)
    }

    /// A fictional street plan for the offline sample. Even an empty
    /// SwiftUI Map could fetch tiles or expose the device's actual region.
    private var diagram: some View {
        GeometryReader { proxy in
            let w = proxy.size.width, h = proxy.size.height
            let point: (CGFloat, CGFloat) -> CGPoint = { CGPoint(x: w * $0, y: h * $1) }
            let start = point(0.44, 0.71)
            let points = places.pins.count == 1 ? [point(0.63, 0.39)] :
                [point(0.29, 0.39), point(0.72, 0.24), point(0.79, 0.71)]
            ZStack(alignment: .topLeading) {
                Canvas { context, size in
                    context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(theme.chosen))
                    let park = CGRect(origin: point(-0.04, 0.43), size: CGSize(width: w * 0.33, height: h * 0.57))
                    context.fill(Path(roundedRect: park, cornerRadius: 14), with: .color(.green.opacity(0.22)))
                    func road(_ width: CGFloat, _ points: CGPoint...) {
                        var line = Path()
                        line.addLines(points)
                        context.stroke(line, with: .color(theme.isDark ? theme.canvas : theme.raised), lineWidth: width)
                    }
                    for x: CGFloat in [0.1, 0.29, 0.44, 0.63, 0.87] {
                        road(6, point(x - 0.06, 0), point(x, 0.39), point(x, x == 0.1 ? 0.39 : 1))
                    }
                    road(9, point(0, 0.12), point(0.58, 0.12), point(0.72, 0.24), point(1, 0.24))
                    road(6, point(0.3, 0.54), point(0.63, 0.54), point(1, 0.47))
                    road(7, point(0.1, 1), point(0.29, 0.71), point(1, 0.71))
                    road(6, point(0.44, 0.91), point(0.8, 0.91), point(1, 0.8))
                    road(13, point(0, 0.39), point(0.72, 0.39), point(1, 0.04))
                    func label(_ name: String, at position: CGPoint) {
                        let text = Text(verbatim: name).font(.system(size: 10, weight: .medium))
                            .foregroundColor(theme.text.opacity(0.75))
                        context.draw(text, at: position)
                    }
                    label("Rua das Nuvens", at: point(0.32, 0.12))
                    label("Rua do Jardim", at: point(0.49, 0.39))
                    label("Largo do Sol", at: point(0.65, 0.91))
                    if places.showingRoute {
                        let end = points[places.selection]
                        var route = Path()
                        route.move(to: start)
                        route.addLine(to: CGPoint(x: end.x, y: start.y))
                        route.addLine(to: end)
                        context.stroke(route, with: .color(theme.unread), style: .init(lineWidth: 3, lineCap: .round, dash: [3, 6]))
                    }
                }.accessibilityHidden(true)
                if places.origin != nil || places.showingRoute { dot.position(start).accessibilityHidden(true) }
                ForEach(places.pins.indices, id: \.self) { index in
                    pin(index, detail: $detail).position(points[index]).zIndex(places.selection == index ? 1 : 0)
                }
            }
        }
    }
}
