import HermesBotUI
import MapKit
import SwiftUI

struct CoffeeList: View {
    let request: OutingRequest
    let places: OutingPlaces
    let theme: Theme
    @State private var expanded = false
    @State private var detail: MKMapItem?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(places.pins.indices, id: \.self) { index in
                if index > 0 { Divider() }
                let place = places.pins[index]
                if let item = place.detailItem {
                    Button {
                        places.selection = index
                        detail = item
                    } label: { row(place) }
                    .accessibilityHint("Show place details")
                } else {
                    row(place)
                }
            }
            if !request.sample {
                Button { expanded = true } label: {
                    Label("Show on map", systemImage: "map")
                        .font(.subheadline.weight(.medium))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(theme.raised, in: Capsule())
                        .overlay(Capsule().strokeBorder(theme.hairline))
                        .contentShape(Capsule())
                }
            }
        }
        .buttonStyle(.plain)
        .mapItemDetailSheet(item: $detail)
        .sheet(isPresented: $expanded) {
            OutingMap.ExpandedMap(map: OutingMap(request: request, places: places, theme: theme))
        }
    }

    private func row(_ place: OutingPlace) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                let title = Text(verbatim: place.name).font(.subheadline.weight(.semibold))
                let time = Text(verbatim: place.travel ?? "").font(.footnote).foregroundStyle(theme.secondaryText)
                if place.travel != nil {
                    ViewThatFits(in: .horizontal) {
                        HStack { title.fixedSize(); Spacer(minLength: 0); time.fixedSize() }
                        VStack(alignment: .leading, spacing: 2) { title; time }
                    }
                } else {
                    title
                }
                if !place.address.isEmpty {
                    Text(verbatim: place.address).font(.footnote).foregroundStyle(theme.secondaryText)
                }
            }
            Spacer(minLength: 0)
            if place.detailItem != nil {
                Image(systemName: "chevron.right").font(.footnote.weight(.medium)).foregroundStyle(theme.secondaryText)
            }
        }
        .multilineTextAlignment(.leading).frame(minHeight: 44).contentShape(Rectangle())
    }
}
