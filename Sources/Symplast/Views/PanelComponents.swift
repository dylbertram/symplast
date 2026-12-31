import SwiftUI

/// Keep the AppKit popover and SwiftUI content on the same sizing grid.
enum Layout {
    static let panelWidth: CGFloat = 396
    static let headerHeight: CGFloat = 44
    static let footerHeight: CGFloat = 36
    static let sessionRowHeight: CGFloat = 88
    static let savedRowHeight: CGFloat = 48
    static let sectionHeight: CGFloat = 22
    static let bannerHeight: CGFloat = 100
    static let errorHeight: CGFloat = 28
    static let formHeight: CGFloat = 460
    static let browserHeight: CGFloat = 420
    static let previewHeight: CGFloat = 480
    static let settingsHeight: CGFloat = 620

    static func listHeight(sessionCount: Int, savedCount: Int, daemonAvailable: Bool, hasError: Bool) -> CGFloat {
        var height = headerHeight + footerHeight + 2
        if sessionCount + savedCount == 0 {
            height += 144
        } else {
            if sessionCount > 0 {
                if savedCount > 0 { height += sectionHeight }
                height += CGFloat(sessionCount) * sessionRowHeight
            }
            if savedCount > 0 {
                height += sectionHeight + CGFloat(savedCount) * savedRowHeight
            }
            height += 4
        }
        if !daemonAvailable { height += bannerHeight }
        if hasError { height += errorHeight }
        return min(620, height)
    }
}

struct PanelHeader: View {
    let title: String
    let back: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            PanelIconButton(symbol: "chevron.left", label: "Back", action: back)
            Text(title).font(.system(size: 13, weight: .semibold))
            Spacer()
        }
        .padding(.horizontal, 10)
        .frame(height: Layout.headerHeight)
    }
}

struct PanelIconButton: View {
    let symbol: String
    let label: String
    var disabled = false
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 24, height: 24)
                .background(isHovered && !disabled ? Color.primary.opacity(0.07) : .clear,
                            in: RoundedRectangle(cornerRadius: 4))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .disabled(disabled)
        .opacity(disabled ? 0.4 : 1)
        .onHover { isHovered = $0 }
        .help(label)
        .accessibilityLabel(label)
    }
}

struct PanelSection<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8, content: content)
            .padding(.vertical, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct StatusLabel: View {
    let state: SyncState

    var body: some View {
        Label(state.label, systemImage: state.symbol)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(state.color)
            .fixedSize()
    }
}

/// Make the label and surrounding row part of the disclosure's button, rather
/// than limiting the target to the native macOS disclosure triangle.
struct FullWidthDisclosureStyle: DisclosureGroupStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                configuration.isExpanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: configuration.isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .medium))
                        .frame(width: 10)
                        .accessibilityHidden(true)
                    configuration.label
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(configuration.isExpanded ? "Expanded" : "Collapsed")
            if configuration.isExpanded {
                configuration.content
            }
        }
    }
}

struct InlineError: View {
    let message: String
    var onDismiss: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            Label {
                Text(ErrorSummary.short(message))
                    .lineLimit(1)
                    .truncationMode(.tail)
            } icon: {
                Image(systemName: "exclamationmark.circle.fill")
            }
            .font(.system(size: 11))
            .foregroundStyle(PanelColors.critical)
            .textSelection(.enabled)
            .help(message)
            .contextMenu { Button("Copy full error", action: copy) }
            .accessibilityAction(named: "Copy full error", copy)
            .frame(maxWidth: .infinity, alignment: .leading)

            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Dismiss")
                .accessibilityLabel("Dismiss error")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: Layout.errorHeight)
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(message, forType: .string)
    }
}
