import SwiftUI

/// How large a row's action menu draws.  Each list passes one size for all
/// of its rows, so the menus in a list always match.
enum RowActionMenuSize {
    /// The dashboard's Activity lists: the size the Coolify workload menu
    /// has always drawn at, which is the look every row now copies.
    case regular
    /// The compact activity columns in the drop-down and the Overview, whose
    /// rows are set in 9 to 11 point type and whose height is bounded.
    case compact

    /// The label's font, pinned so a menu never takes its size from the
    /// font of the row around it.
    var font: Font {
        switch self {
        case .regular: return .body
        case .compact: return .system(size: 11)
        }
    }

    /// The width of the action column, so the menus line up from row to row
    /// whatever the readings before them.
    var columnWidth: CGFloat {
        switch self {
        case .regular: return 34
        case .compact: return 28
        }
    }
}

/// The circled-ellipsis action menu at the end of every activity row: Mac
/// processes, server processes and Coolify workloads all draw this one view,
/// so the three lists cannot drift apart again (HH-252).
///
/// The look is the Coolify workload menu's: an icon-only circled ellipsis in
/// a borderless menu, with the system's own chevron beside it.  A menu that
/// cannot be used at all is disabled and says why; a partial restriction,
/// such as a protected Mac process that can still be sampled, is only a
/// note, so the menu stays usable.
struct RowActionMenu<Items: View>: View {
    /// What VoiceOver and the tooltip say, such as "Actions for nginx on the server".
    let accessibilityLabel: String
    /// Set only when the whole menu is unusable: it disables the menu and
    /// becomes the hint and the tooltip.
    var unavailableReason: String? = nil
    /// A partial restriction, shown as the hint and the tooltip without
    /// disabling the menu.
    var note: String? = nil
    var size: RowActionMenuSize = .regular
    @ViewBuilder var items: () -> Items

    var body: some View {
        Menu {
            items()
        } label: {
            Label("Actions", systemImage: "ellipsis.circle")
                .labelStyle(.iconOnly)
                .font(size.font)
        }
        .menuStyle(.borderlessButton)
        // Pinned on the menu as well as its label: the borderless menu is
        // drawn by AppKit, and either level may be the one it reads.
        .font(size.font)
        .fixedSize()
        .disabled(unavailableReason != nil)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint(unavailableReason ?? note ?? "")
        .help(unavailableReason ?? note ?? accessibilityLabel)
        // A minimum, so a glyph wider than the column pushes the row's
        // readings over rather than drawing on top of them.
        .frame(minWidth: size.columnWidth, alignment: .trailing)
    }
}
