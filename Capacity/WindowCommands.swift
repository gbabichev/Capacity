import SwiftUI

/// What the front window can currently do, for the menu bar. A nil action
/// means the menu item is unavailable.
struct WindowActions {
    var openFolder: (() -> Void)?
    var goBack: (() -> Void)?
    var rescan: (() -> Void)?
}

private struct WindowActionsKey: FocusedValueKey {
    typealias Value = WindowActions
}

extension FocusedValues {
    var windowActions: WindowActions? {
        get { self[WindowActionsKey.self] }
        set { self[WindowActionsKey.self] = newValue }
    }
}

struct WindowCommands: Commands {
    @FocusedValue(\.windowActions) private var actions

    var body: some Commands {
        CommandGroup(after: .newItem) {
            button("Open Folder…", systemImage: "folder", action: actions?.openFolder)
                .keyboardShortcut("o")
        }
        CommandGroup(before: .toolbar) {
            button("Back", systemImage: "chevron.backward", action: actions?.goBack)
                .keyboardShortcut("[")
            button("Rescan", systemImage: "arrow.clockwise", action: actions?.rescan)
                .keyboardShortcut("r")
            Divider()
        }
    }

    private func button(_ title: String, systemImage: String, action: (() -> Void)?) -> some View {
        Button {
            action?()
        } label: {
            Label(title, systemImage: systemImage)
        }
        .disabled(action == nil)
    }
}
