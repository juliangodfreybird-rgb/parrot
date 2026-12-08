import SwiftUI

/// Decides whether the first-launch tutorial appears on its own.
enum TutorialPolicy {
    static let seenKey = "hasSeenTutorial"

    static func shouldAutoShow(hasSeen: Bool, environment: [String: String]) -> Bool {
        #if DEBUG
        if environment["PARROT_DEMO_TUTORIAL"] == "1" { return true }
        #endif
        if hasSeen { return false }
        if environment["PARROT_DEMO"] == "1" || environment["XCTestConfigurationFilePath"] != nil { return false }
        return true
    }

    static func startPage(environment: [String: String], pageCount: Int) -> Int {
        #if DEBUG
        if let raw = environment["PARROT_DEMO_TUTORIAL_PAGE"], let index = Int(raw) {
            return min(max(index, 0), pageCount - 1)
        }
        #endif
        return 0
    }
}

/// Shows the tutorial once, on first launch.
struct TutorialLauncher: ViewModifier {
    @AppStorage(TutorialPolicy.seenKey) private var hasSeen = false
    @State private var presented = false
    let onPresentationChange: (Bool) -> Void

    func body(content: Content) -> some View {
        content
            .onAppear {
                if TutorialPolicy.shouldAutoShow(hasSeen: hasSeen, environment: ProcessInfo.processInfo.environment) {
                    onPresentationChange(true)
                    presented = true
                }
            }
            .fullScreenCover(isPresented: $presented, onDismiss: { onPresentationChange(false) }) {
                TutorialView()
            }
    }
}

extension View {
    func showsTutorialOnFirstLaunch(onPresentationChange: @escaping (Bool) -> Void) -> some View {
        modifier(TutorialLauncher(onPresentationChange: onPresentationChange))
    }
}

struct TutorialRow: Identifiable {
    let id = UUID()
    let symbol: String
    let title: String
    let detail: String
    var tint: Color = ParrotPalette.accent
}

struct TutorialPage: Identifiable {
    let id = UUID()
    let symbol: String?   // nil means the Parrot logo
    let title: String
    let subtitle: String?
    let rows: [TutorialRow]
}

let tutorialPages: [TutorialPage] = [
    TutorialPage(symbol: nil, title: "Welcome to Parrot", subtitle: "Move your iPhone’s location anywhere.", rows: [
        TutorialRow(symbol: "location.fill", title: "Teleport anywhere",
                    detail: "Search or drop a pin to jump there."),
        TutorialRow(symbol: "point.topleft.down.to.point.bottomright.curvepath", title: "Walk, bike, or drive routes",
                    detail: "Plan a route and watch your iPhone follow it."),
        TutorialRow(symbol: "gamecontroller", title: "Steer with a joystick",
                    detail: "Move around the map by hand, in real time.")
    ]),
    TutorialPage(symbol: "antenna.radiowaves.left.and.right", title: "Get connected",
                 subtitle: "Set up Parrot on this iPhone.", rows: [
        TutorialRow(symbol: "hammer", title: "Turn on Developer Mode",
                    detail: "Settings → Privacy & Security. Then restart."),
        TutorialRow(symbol: "lock.shield", title: "Turn on LocalDevVPN",
                    detail: "Keep other VPNs off."),
        TutorialRow(symbol: "doc.badge.plus", title: "Pairing file",
                    detail: "Added automatically from Parrot for Mac, or AirDrop one from iloader."),
        TutorialRow(symbol: "iphone.gen3", title: "Check the iPhone icon",
                    detail: "Red slash = disconnected. Teal = ready. Orange = unsure. Teal fill = faking.")
    ]),
    TutorialPage(symbol: "wifi", title: "No Wi-Fi?",
                 subtitle: "Connecting needs Wi-Fi or Airplane Mode.", rows: [
        TutorialRow(symbol: "wifi", title: "Any Wi-Fi works",
                    detail: "Even without internet."),
        TutorialRow(symbol: "airplane", title: "On mobile data",
                    detail: "Airplane Mode on, start faking, then off."),
        TutorialRow(symbol: "magnifyingglass", title: "Search needs internet",
                    detail: "Or tap the map. Wi-Fi Assist helps.")
    ]),
    TutorialPage(symbol: "location.fill", title: "Teleport",
                 subtitle: "Jump to any place on Earth.", rows: [
        TutorialRow(symbol: "magnifyingglass", title: "Search or tap the map",
                    detail: "Find a place or coordinates, or tap to drop a pin."),
        TutorialRow(symbol: "location.fill", title: "Teleport here",
                    detail: "Move your iPhone to the pin."),
        TutorialRow(symbol: "arrow.uturn.backward", title: "Restore real location",
                    detail: "Tap Restore real location on the map."),
        TutorialRow(symbol: "circle.fill", title: "The orange dot is you",
                    detail: "It shows your real location while faking is off.",
                    tint: ParrotPalette.parrotOrange)
    ]),
    TutorialPage(symbol: "point.topleft.down.to.point.bottomright.curvepath", title: "Routes",
                 subtitle: "Send your iPhone on a trip.", rows: [
        TutorialRow(symbol: "mappin.and.ellipse", title: "Add stops",
                    detail: "In Route, touch and hold the map to add stops."),
        TutorialRow(symbol: "figure.walk", title: "Walk, Bike, or Drive",
                    detail: "Each mode has its own speed."),
        TutorialRow(symbol: "road.lanes", title: "Follow real roads",
                    detail: "In route options, turn it off for straight lines."),
        TutorialRow(symbol: "pause.fill", title: "Pause or stop any time",
                    detail: "Use Pause or Stop in the status bar.")
    ]),
    TutorialPage(symbol: "figure.walk.motion", title: "Wander and House",
                 subtitle: "Lifelike movement, without steering.", rows: [
        TutorialRow(symbol: "figure.walk.motion", title: "Wander",
                    detail: "Town follows streets. Park follows paths you draw."),
        TutorialRow(symbol: "house.fill", title: "House",
                    detail: "Mark 3 or more corners to move slowly inside."),
        TutorialRow(symbol: "bed.double.fill", title: "Bedroom and activity",
                    detail: "Add a bedroom for nights and set activity."),
        TutorialRow(symbol: "play.fill", title: "Start, pause, stop",
                    detail: "Use the controls at the top of each tab.")
    ]),
    TutorialPage(symbol: "gamecontroller", title: "Joystick",
                 subtitle: "Steer in real time.", rows: [
        TutorialRow(symbol: "gamecontroller", title: "Show the joystick",
                    detail: "Tap the Joystick button on the map."),
        TutorialRow(symbol: "hand.draw", title: "Drag to move",
                    detail: "Past the edge is full speed."),
        TutorialRow(symbol: "arrow.up.left.and.arrow.down.right", title: "Make it bigger",
                    detail: "Tap Expand for a larger pad."),
        TutorialRow(symbol: "lock.fill", title: "Keep moving",
                    detail: "Tap Lock to keep moving."),
        TutorialRow(symbol: "bolt.fill", title: "Turbo",
                    detail: "Up to 10 mph with Advanced controls.",
                    tint: ParrotPalette.parrotOrange)
    ]),
    TutorialPage(symbol: "checkmark.shield", title: "Keep it running",
                 subtitle: "A few things to know.", rows: [
        TutorialRow(symbol: "lock.iphone", title: "Locking is fine",
                    detail: "Lock your iPhone or use other apps."),
        TutorialRow(symbol: "xmark.app", title: "Don’t swipe Parrot away",
                    detail: "Quitting ends the fake location."),
        TutorialRow(symbol: "calendar.badge.clock", title: "Renews every 7 days",
                    detail: "Parrot for Mac renews it over USB or Wi-Fi."),
        TutorialRow(symbol: "gearshape", title: "More in Settings",
                    detail: "Change units or reopen this tour.")
    ])
]

struct TutorialView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage(TutorialPolicy.seenKey) private var hasSeen = false
    @State private var page: Int

    init() {
        _page = State(initialValue: TutorialPolicy.startPage(environment: ProcessInfo.processInfo.environment,
                                                              pageCount: tutorialPages.count))
    }

    private var isLast: Bool { page == tutorialPages.count - 1 }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Button("Skip", action: finish)
                    .font(.body)
                    .foregroundStyle(ParrotPalette.accent)
                    .opacity(isLast ? 0 : 1)
                    .disabled(isLast)
                    .accessibilityHidden(isLast)
            }
            .padding(.horizontal, 24)
            .frame(height: 44)

            TabView(selection: $page) {
                ForEach(Array(tutorialPages.enumerated()), id: \.offset) { index, item in
                    TutorialPageView(page: item, isCurrent: index == page).tag(index)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .clipped()
            .tutorialSoftBottomEdge()

            VStack(spacing: 16) {
                PageDots(count: tutorialPages.count, current: page)
                continueButton
            }
            .frame(maxWidth: 500)
            .padding(.horizontal, 24)
            .padding(.top, 16)
            .padding(.bottom, 16)
            .frame(maxWidth: .infinity)
            .background(Color(.systemBackground))
        }
        .frame(maxWidth: .infinity)
        .background(Color(.systemBackground))
        .interactiveDismissDisabled()
    }

    @ViewBuilder private var continueButton: some View {
        let title = isLast ? "Get Started" : "Continue"
        Button {
            if isLast { finish() } else { withAnimation { page += 1 } }
        } label: {
            Text(title).frame(maxWidth: .infinity)
        }
        .tutorialPrimaryButton()
    }

    private func finish() {
        hasSeen = true
        dismiss()
    }
}

private extension View {
    @ViewBuilder func tutorialSoftBottomEdge() -> some View {
        if #available(iOS 26, *) {
            self.scrollEdgeEffectStyle(.soft, for: .bottom)
        } else {
            self
        }
    }

    @ViewBuilder func tutorialPrimaryButton() -> some View {
        if #available(iOS 26, *) {
            self.font(.body.weight(.semibold))
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
                .tint(ParrotPalette.accent)
        } else {
            self.buttonStyle(ParrotPrimaryButtonStyle())
        }
    }
}

private struct PageDots: View {
    let count: Int
    let current: Int

    var body: some View {
        HStack(spacing: 8) {
            ForEach(0..<count, id: \.self) { index in
                Circle()
                    .fill(index == current ? ParrotPalette.accent : Color.secondary.opacity(0.3))
                    .frame(width: 8, height: 8)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Page \(current + 1) of \(count)")
    }
}

private struct TutorialPageView: View {
    let page: TutorialPage
    let isCurrent: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var bounce = 0

    var body: some View {
        GeometryReader { geometry in
            scrollContent(compact: geometry.size.height < 520)
        }
        .onChange(of: isCurrent) { _, now in if now { bounce += 1 } }
        .onAppear { if isCurrent { bounce += 1 } }
    }

    private func scrollContent(compact: Bool) -> some View {
        ScrollView {
            VStack(spacing: compact ? 16 : 28) {
                hero(compact: compact)
                    .accessibilityHidden(true)
                    .padding(.top, 12)
                VStack(spacing: 8) {
                    Text(page.title)
                        .font(.largeTitle.bold())
                        .multilineTextAlignment(.center)
                        .accessibilityAddTraits(.isHeader)
                    if let subtitle = page.subtitle {
                        Text(subtitle)
                            .font(.body)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                }
                VStack(alignment: .leading, spacing: compact ? 12 : 24) {
                    ForEach(page.rows) { row in
                        HStack(alignment: .top, spacing: 16) {
                            Image(systemName: row.symbol)
                                .font(.title2)
                                .foregroundStyle(row.tint)
                                .frame(width: 30)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.title).font(.headline)
                                Text(row.detail)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 0)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            .frame(maxWidth: 500)
            .padding(.horizontal, 28)
            .padding(.bottom, compact ? 16 : 24)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    @ViewBuilder private func hero(compact: Bool) -> some View {
        if let symbol = page.symbol {
            symbolHero(symbol, compact: compact)
        } else {
            let size: CGFloat = compact ? 96 : 112
            Image("ParrotLogo")
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: 25, style: .continuous))
                .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
        }
    }

    @ViewBuilder private func symbolHero(_ name: String, compact: Bool) -> some View {
        let image = Image(systemName: name)
            .font(.system(size: compact ? 64 : 80, weight: .regular))
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(ParrotPalette.accent)
            .frame(height: compact ? 80 : 96)
        if #available(iOS 17.0, *), !reduceMotion {
            image.symbolEffect(.bounce, value: bounce)
        } else {
            image
        }
    }
}
