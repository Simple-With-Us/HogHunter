import AppKit
import SwiftUI

// Shared pieces for the Mac and server sections (HH-252, owner request 2:
// "style the Mac and server sections alike").  Both hosts draw their cards,
// headings, headline tiles and stale marker through these, so the two pages
// cannot drift apart again one padding value at a time.

/// How dense a card is.  Regular is the dashboard's host pages; compact is
/// the menu bar drop-down and the Overview's side-by-side columns.
enum HHDensity {
    case regular
    case compact
}

/// The one card surface.  Regular is the look the Mac's meters had (padding
/// 10, a continuous 10-point corner and a faint outline); compact keeps the
/// drop-down's existing recipe (padding 5, a 6-point corner, no outline) so
/// the size-bounded drop-down does not move by a pixel.
struct HHCardStyle: ViewModifier {
    var density: HHDensity

    func body(content: Content) -> some View {
        switch density {
        case .regular:
            let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
            content
                .padding(10)
                .background(shape.fill(Color(nsColor: .controlBackgroundColor)))
                .overlay(shape.stroke(Color.primary.opacity(0.08), lineWidth: 1).allowsHitTesting(false))
        case .compact:
            content
                .padding(5)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
        }
    }
}

extension View {
    /// Draws the view on the shared card surface.
    func hhCard(_ density: HHDensity = .regular) -> some View {
        modifier(HHCardStyle(density: density))
    }
}

/// A section heading: an optional accent icon, a Title Case title, and an
/// optional trailing control (a sort picker, a caption).  The title alone
/// carries the header trait, so a screen reader's heading rotor lands on it
/// and not on the controls beside it.
struct HHSectionHeader<Trailing: View>: View {
    let title: String
    var systemImage: String?
    var density: HHDensity
    private let trailing: Trailing

    init(_ title: String, systemImage: String? = nil, density: HHDensity = .regular,
         @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.systemImage = systemImage
        self.density = density
        self.trailing = trailing()
    }

    var body: some View {
        HStack(alignment: .lastTextBaseline, spacing: density == .regular ? 6 : 5) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: density == .regular ? 11 : 10))
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
            }
            Text(title)
                .font(.system(size: density == .regular ? 12 : 10.5, weight: .semibold))
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 4)
            trailing
        }
    }
}

extension HHSectionHeader where Trailing == EmptyView {
    init(_ title: String, systemImage: String? = nil, density: HHDensity = .regular) {
        self.init(title, systemImage: systemImage, density: density) { EmptyView() }
    }
}

/// The small "Mac" / "Server" heading at the top of a compact host column:
/// a secondary icon, the host's title, an optional stale chip or badge, and
/// the column's headline number in primary digits (Jay, 2026-11-20: numbers
/// read in black; severity color stays on the bars).
struct HHHostColumnHeader<Accessory: View>: View {
    let systemImage: String
    let title: String
    var value: String?
    /// Shown on hover over the title: the server's host name, so the visible
    /// title can say "Server" on every column.
    var help: String?
    private let accessory: Accessory

    init(systemImage: String, title: String, value: String? = nil, help: String? = nil,
         @ViewBuilder accessory: () -> Accessory) {
        self.systemImage = systemImage
        self.title = title
        self.value = value
        self.help = help
        self.accessory = accessory()
    }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(title)
                .font(.system(size: 9.5, weight: .medium))
                .lineLimit(1)
                .help(help ?? title)
                .accessibilityLabel(help ?? title)
            accessory
            Spacer(minLength: 2)
            if let value {
                Text(value)
                    .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(value == "—" ? .secondary : .primary)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
    }
}

extension HHHostColumnHeader where Accessory == EmptyView {
    init(systemImage: String, title: String, value: String? = nil, help: String? = nil) {
        self.init(systemImage: systemImage, title: title, value: value, help: help) { EmptyView() }
    }
}

/// A headline reading on a host page: title and value on one line, a graph or
/// bar under it, and one caption line.  The Mac and the server both draw CPU,
/// Memory and Swap with it, and the server draws its disks with it too.
///
/// The graphic keeps its own height (a 30-point chart for CPU, a bar's
/// intrinsic height otherwise); a row of tiles evens out through
/// `fixedSize(horizontal: false, vertical: true)` on the row, since the tile
/// fills whatever height it is given.
struct HHMetricTile<Graphic: View>: View {
    let title: String
    /// Nil draws a secondary dash: the reading is not there, never zero.
    let value: String?
    let caption: String
    var help: String?
    /// Spoken instead of the value and caption when they are abbreviated.
    var accessibilityValue: String?
    private let graphic: Graphic

    init(title: String, value: String?, caption: String, help: String? = nil,
         accessibilityValue: String? = nil, @ViewBuilder graphic: () -> Graphic) {
        self.title = title
        self.value = value
        self.caption = caption
        self.help = help
        self.accessibilityValue = accessibilityValue
        self.graphic = graphic()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                Text(value ?? "—")
                    .font(.system(size: 13, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(value == nil ? .secondary : .primary)
                    .lineLimit(1)
                    .fixedSize()
            }
            graphic
            Text(caption)
                .font(.system(size: 10).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .hhCard(.regular)
        .help(help ?? caption)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(accessibilityValue ?? [value, caption].compactMap { $0 }.joined(separator: ", "))
    }
}

/// A severity-tinted bar for a tile, clamped to 0...1.
struct HHBar: View {
    let fraction: Double
    let tint: Color

    var body: some View {
        ProgressView(value: fraction.isFinite ? min(max(fraction, 0), 1) : 0)
            .tint(tint)
    }
}

/// The one stale marker, on both hosts and at both densities.  The Mac's late
/// readings and the server's failing refresh used four different markers
/// (an orange 8-point word, a primary "Stale ·" prefix, a " · Stale" suffix
/// on a drive name and a caution chip); this is the caution chip, whose ink
/// and fill stay above 4.5:1 in Light and Dark.
struct HHStaleChip: View {
    var help: String
    var size: CGFloat = 10

    var body: some View {
        ContrastChip(text: "Stale", tone: .caution, size: size)
            .fixedSize()
            .help(help)
    }
}

/// What a host section says while it has no reading.  One set of words for
/// both hosts, where there used to be eight.
enum HHReadingText {
    /// The Mac's first CPU reading needs two samples.
    static let measuring = "Measuring…"
    /// A server read is in flight.
    static let reading = "Reading the server…"
    /// Nothing is being read and nothing has arrived.
    static let none = "No reading yet"
}

/// One colour palette for every disk bar, the dashboard's calm / elevated /
/// hot, with each host's own thresholds.  A Mac disk uses the mounted drive
/// list's and the Mac's flagged issues' 85% and 95%; a server disk uses
/// `Severity.forDisk`'s 75% and 90%, the thresholds the server's flagged
/// issues and the phone's server device bars use, so one server disk reads
/// the same colour on the Mac and the phone.  No alert threshold changes
/// here.  Used only on bars and fills, never on numbers
/// (NumbersStayBlackTests).
enum HHDiskTint {
    enum Host {
        case mac
        case server
    }

    static func severity(usedFraction: Double, host: Host = .mac) -> Severity {
        guard usedFraction.isFinite else { return .calm }
        switch host {
        case .server:
            return Severity.forDisk(usedFraction)
        case .mac:
            if usedFraction >= 0.95 { return .hot }
            if usedFraction >= 0.85 { return .elevated }
            return .calm
        }
    }

    static func color(usedFraction: Double, host: Host = .mac) -> Color {
        severity(usedFraction: usedFraction, host: host).color
    }
}
