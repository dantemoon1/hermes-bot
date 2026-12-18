import HermesBotUI
import HermesBotCore
import SwiftUI

struct OutingCard: View {
    let request: OutingRequest
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openURL) private var openURL
    private var theme: Theme { Theme(scheme) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch request.state {
            case .loading:
                ProgressView().padding(10)
            case .message(let message):
                Card(theme) { Text(message).font(.subheadline) }
            case .closed(let message):
                Text(message).font(.subheadline).foregroundStyle(theme.secondaryText)
            case let .connect(kind, sources):
                Card(theme) {
                    let name = kind.rawValue.capitalized
                    CardHeader(symbol: kind == .calendar ? "calendar" : "checklist",
                               title: "Connect \(name)", waits: nil, since: .now, theme: theme)
                    if sources.access(kind) == .denied {
                        Text("\(name) access is off for Hermie.")
                        SystemAccess()
                    } else if sources.access(kind) == .unavailable {
                        Text("\(name) is restricted on this \(Device.name).")
                    } else {
                        Text(kind == .calendar ? "Use your next meeting’s location to search nearby in Maps." : "Use your default list for place reminders.")
                        if !request.sample { Text(sources.disclosure).font(.footnote).foregroundStyle(theme.secondaryText) }
                        actions(sources.access(kind) == .connected ? "Continue" : "Connect", perform: request.connectSource)
                    }
                }.font(.subheadline)
            case .ask(let access):
                Card(theme) {
                    let location = access == .location
                    CardHeader(symbol: location ? "location" : "alarm", title: access.title,
                               waits: nil, since: .now, theme: theme)
                    Text(location ? "Use your current location when you ask in bot chats on this \(Device.name)."
                         : "Let Hermie set alarms and timers on this \(Device.name) when you ask.")
                        .font(.subheadline)
                    if location && !request.sample {
                        Text("Your Hermes server doesn’t receive your location.")
                            .font(.footnote).foregroundStyle(theme.secondaryText)
                    }
                    actions(location ? "Use location" : "Allow alarms", perform: request.allow)
                }
            case .denied(let access):
                Card(theme) {
                    CardHeader(symbol: access == .location ? "location" : "alarm", title: access.title,
                               waits: nil, since: .now, theme: theme)
                    Text(access.denial)
                    pill("Open Settings", primary: true, wide: true) {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                }.font(.subheadline)
            case .places(let places):
                Card(theme) { map(places) }
                if let explanation = places.explanation {
                    Text(verbatim: explanation)
                        .font(.body)
                        .padding(.horizontal, 14).padding(.vertical, 10)
                        .background(theme.bubble, in: RoundedRectangle(cornerRadius: 20))
                        .padding(.trailing, 22)
                }
            case .scheduled(let date, let timer, let canceled):
                if let timer, !canceled, date > .now {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        countdown(timer, left: Int(max(0, ceil(date.timeIntervalSince(context.date)))), canceled: false)
                    }
                } else if let timer {
                    countdown(timer, left: 0, canceled: canceled)
                } else if canceled || date <= .now {
                    alarm(date, live: false, canceled: canceled)
                } else {
                    TimelineView(.explicit([date])) { context in
                        alarm(date, live: context.date < date, canceled: false)
                    }
                }
            case .saved(let place, _, let removed):
                if case let .reminder(title, _, leaving) = request.intent {
                    receipt("checklist", removed ? "Reminder removed" : "Added to Reminders", title,
                            detail: leaving ? "Leaving \(place)" : "Arriving at \(place)", undo: !removed, canceled: removed)
                }
            }
            if let note = request.note { Text(note).font(.footnote).foregroundStyle(theme.secondaryText) }
        }
        .foregroundStyle(theme.text)
        .bubbleWidth()
    }

    private func countdown(_ timer: Int, left: Int, canceled: Bool) -> some View {
        let live = left > 0
        let value = live ? Duration.seconds(left).formatted(.time(pattern: left >= 3600 ? .hourMinuteSecond : .minuteSecond))
            : Duration.seconds(timer).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated))
        return receipt("timer", canceled ? "Timer canceled" : live ? "Timer started" : "Timer finished",
                       value, undo: live, canceled: canceled)
    }

    private func alarm(_ date: Date, live: Bool, canceled: Bool) -> some View {
        receipt("alarm", canceled ? "Alarm canceled" : live ? "Alarm set" : "Alarm time passed",
                date.formatted(.dateTime.month(.abbreviated).day().hour().minute()), undo: live, canceled: canceled)
    }

    private func actions(_ title: String, perform: @escaping () -> Void) -> some View {
        ViewThatFits(in: .horizontal) {
            // Preserve each title's intrinsic width before distributing spare
            // space. A long trigger label must not wrap opposite a short one.
            HStack(spacing: 8) {
                pill("Not now", wide: true, singleLine: true, action: request.decline)
                pill(title, primary: true, wide: true, singleLine: true, action: perform)
            }
            VStack(spacing: 8) {
                pill(title, primary: true, wide: true, action: perform)
                pill("Not now", wide: true, action: request.decline)
            }
        }
    }

    private func pill(_ title: String, primary: Bool = false, wide: Bool = false,
                      singleLine: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.subheadline.weight(.medium))
                .multilineTextAlignment(.center)
                .lineLimit(singleLine ? 1 : nil)
                .fixedSize(horizontal: singleLine, vertical: true)
                .foregroundStyle(primary ? theme.canvas : theme.text)
                .padding(.horizontal, 14).padding(.vertical, 7)
                .frame(maxWidth: wide ? .infinity : nil, minHeight: wide ? 44 : nil)
                .background(primary ? theme.text : theme.raised, in: Capsule())
                .overlay(Capsule().strokeBorder(primary ? .clear : theme.hairline))
                .frame(minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func receipt(_ symbol: String, _ status: String, _ value: String, detail: String? = nil,
                         undo: Bool, canceled: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(status).font(.footnote)
                Text(verbatim: value).font(.subheadline.weight(.medium)).monospacedDigit()
                    .strikethrough(canceled).foregroundStyle(canceled ? theme.secondaryText : theme.text)
                if let detail { Text(verbatim: detail).font(.footnote) }
            }.accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            if undo { pill("Undo", action: request.undo).fixedSize(horizontal: true, vertical: false) }
        }
        .frame(minHeight: 44).foregroundStyle(theme.secondaryText)
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(theme.bubble, in: RoundedRectangle(cornerRadius: 18))
    }

    @ViewBuilder private func map(_ places: OutingPlaces) -> some View {
        let header = places.listFirst ? "Coffee " + places.header.prefix(1).lowercased() + places.header.dropFirst() : places.header
        Label(header, systemImage: "mappin.and.ellipse").font(.footnote).foregroundStyle(theme.secondaryText)
        if case .reminder(let title, _, _) = request.intent {
            Text(verbatim: title).font(.headline)
        }
        if places.listFirst {
            Divider()
            CoffeeList(request: request, places: places, theme: theme)
        } else {
            mapBody(places)
        }
    }

    @ViewBuilder private func mapBody(_ places: OutingPlaces) -> some View {
        OutingMap(request: request, places: places, theme: theme)
            .id(ObjectIdentifier(places))
        switch places.action {
        case .remind:
            if case .reminder(_, _, let leaving) = request.intent {
                actions(leaving ? "Remind on departure" : "Remind on arrival") { request.choose(places) }
            }
        case .search(let query):
            pill("Find \(query) here", primary: true, wide: true) { request.choose(places) }
        case .directions:
            ViewThatFits(in: .horizontal) {
                HStack {
                    travelTime(places)
                    Spacer(minLength: 0)
                    directions(places).fixedSize(horizontal: true, vertical: false)
                }
                VStack(alignment: .leading, spacing: 4) {
                    travelTime(places)
                    directions(places)
                }
            }
            if places.showingRoute {
                Text("Sample route · Opens in Apple Maps on your \(Device.name)").font(.footnote).foregroundStyle(theme.secondaryText)
            }
        }
        // A pin may overlap another one or be hard to reach on a small map.
        if places.pins.count > 1 {
            Divider()
            VStack(spacing: 0) {
                ForEach(places.pins.indices, id: \.self) { index in
                    if index != places.selection {
                        let pin = places.pins[index]
                        Button {
                            places.selection = index
                        } label: {
                            HStack(spacing: 8) {
                                PlaceNumber(index: index, selected: false, theme: theme)
                                Text(verbatim: pin.name).font(.subheadline.weight(.medium))
                                Spacer(minLength: 0)
                                Text(verbatim: pin.travel ?? pin.address)
                                    .font(.footnote).foregroundStyle(theme.secondaryText)
                                    .lineLimit(2).multilineTextAlignment(.trailing)
                            }
                            .frame(minHeight: 44).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Select this place")
                    }
                }
            }
        }
    }

    @ViewBuilder private func travelTime(_ places: OutingPlaces) -> some View {
        if let travel = places.selected.travel {
            Label(travel, systemImage: places.mode == .walking ? "figure.walk" : "car")
                .font(.subheadline.weight(.medium))
        } else if places.selected.travelUnavailable {
            Text("Travel time unavailable").font(.footnote).foregroundStyle(theme.secondaryText)
        }
    }

    private func directions(_ places: OutingPlaces) -> some View {
        pill(places.showingRoute ? "Hide route" : "Directions") { request.choose(places) }
            .accessibilityHint("To \(places.selected.name)")
    }
}
