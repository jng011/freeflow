import Foundation

/// Each stored action keeps a list of bindings (any of them triggers it). The list lives under
/// `<userDefaultsKey>_list`; the first binding is mirrored to the original single-value key so
/// older builds and code that reads one shortcut keep working.
enum ShortcutStore {
    static let shortcutDidChange = Notification.Name("ShortcutStoreShortcutDidChange")

    static func rawShortcut(for action: ShortcutAction) -> Shortcut? {
        shortcutData(for: action)
            .flatMap { try? JSONDecoder().decode(Shortcut.self, from: $0) }
    }

    /// All stored bindings, ignoring the cleared flag. The first read after updating moves an
    /// old single-value binding into the list (once; the list key then exists).
    static func rawShortcuts(for action: ShortcutAction) -> [Shortcut] {
        if let data = UserDefaults.standard.data(forKey: listUserDefaultsKey(for: action)),
            let list = try? JSONDecoder().decode([Shortcut].self, from: data)
        {
            return list
        }

        guard let single = rawShortcut(for: action) else {
            return []
        }

        if action.isStored, let data = try? JSONEncoder().encode([single]) {
            UserDefaults.standard.set(data, forKey: listUserDefaultsKey(for: action))
        }
        return [single]
    }

    /// The first binding (the one shown where only one fits).
    static func shortcut(for action: ShortcutAction) -> Shortcut? {
        bindings(for: action).first
    }

    /// Every active binding of the action.
    static func bindings(for action: ShortcutAction) -> [Shortcut] {
        guard action.isStored, !isShortcutCleared(for: action) else {
            return []
        }

        return rawShortcuts(for: action)
    }

    /// Replaces all bindings with this one (nil clears the action).
    static func setShortcut(_ shortcut: Shortcut?, for action: ShortcutAction) {
        guard action.isStored else {
            return
        }

        if let shortcut, ShortcutValidator.validationError(for: shortcut, action: action) != nil {
            return
        }

        writeBindings(shortcut.map { [$0] } ?? [], for: action)
    }

    /// Replaces the binding at `index`, or adds one when `index` is past the end.
    static func setShortcut(_ shortcut: Shortcut, at index: Int, for action: ShortcutAction) {
        guard action.isStored else {
            return
        }

        var list = bindings(for: action)
        let others = list.enumerated().filter { $0.offset != index }.map(\.element)
        guard ShortcutValidator.validationError(for: shortcut, action: action, ownBindings: others) == nil else {
            return
        }

        if list.indices.contains(index) {
            list[index] = shortcut
        } else {
            list.append(shortcut)
        }
        writeBindings(list, for: action)
    }

    static func removeShortcut(at index: Int, for action: ShortcutAction) {
        guard action.isStored else {
            return
        }

        var list = bindings(for: action)
        guard list.indices.contains(index) else {
            return
        }

        list.remove(at: index)
        writeBindings(list, for: action)
    }

    /// Sets the whole list (backup import). Invalid or duplicate bindings are dropped.
    static func setShortcuts(_ shortcuts: [Shortcut], for action: ShortcutAction) {
        guard action.isStored else {
            return
        }

        var accepted: [Shortcut] = []
        for shortcut in shortcuts
        where ShortcutValidator.validationError(for: shortcut, action: action, ownBindings: accepted) == nil {
            accepted.append(shortcut)
        }
        writeBindings(accepted, for: action)
    }

    static func seedShortcut(
        _ shortcut: Shortcut,
        for action: ShortcutAction,
        replacingCleared: Bool = false
    ) {
        guard action.isStored,
            rawShortcuts(for: action).isEmpty,
            replacingCleared || !isShortcutCleared(for: action)
        else {
            return
        }

        setShortcut(shortcut, for: action)
    }

    static func removeShortcutStorage(for action: ShortcutAction) {
        guard action.isStored else {
            return
        }

        UserDefaults.standard.removeObject(forKey: action.userDefaultsKey)
        UserDefaults.standard.removeObject(forKey: listUserDefaultsKey(for: action))
        UserDefaults.standard.removeObject(forKey: clearedUserDefaultsKey(for: action))
        ShortcutMigration.removeLegacyCustomRecordingShortcut(for: action)
        ShortcutMigration.removeLegacyKeyboardShortcut(for: action)
        NotificationCenter.default.post(
            name: shortcutDidChange,
            object: action
        )
    }

    static func shortcuts(for actions: [ShortcutAction]) -> [ShortcutAction: [Shortcut]] {
        actions.reduce(into: [:]) { result, action in
            let list = bindings(for: action)
            if !list.isEmpty {
                result[action] = list
            }
        }
    }

    private static func writeBindings(_ list: [Shortcut], for action: ShortcutAction) {
        let defaults = UserDefaults.standard
        if let first = list.first,
            let listData = try? JSONEncoder().encode(list),
            let firstData = try? JSONEncoder().encode(first)
        {
            defaults.set(listData, forKey: listUserDefaultsKey(for: action))
            defaults.set(firstData, forKey: action.userDefaultsKey)
            defaults.removeObject(forKey: clearedUserDefaultsKey(for: action))
        } else {
            defaults.removeObject(forKey: listUserDefaultsKey(for: action))
            defaults.removeObject(forKey: action.userDefaultsKey)
            defaults.set(true, forKey: clearedUserDefaultsKey(for: action))
        }
        ShortcutMigration.removeLegacyCustomRecordingShortcut(for: action)
        ShortcutMigration.removeLegacyKeyboardShortcut(for: action)

        NotificationCenter.default.post(
            name: shortcutDidChange,
            object: action
        )
    }

    private static func shortcutData(for action: ShortcutAction) -> Data? {
        UserDefaults.standard.data(forKey: action.userDefaultsKey)
    }

    static func isShortcutCleared(for action: ShortcutAction) -> Bool {
        UserDefaults.standard.bool(forKey: clearedUserDefaultsKey(for: action))
    }

    private static func clearedUserDefaultsKey(for action: ShortcutAction) -> String {
        "\(action.userDefaultsKey)_cleared"
    }

    private static func listUserDefaultsKey(for action: ShortcutAction) -> String {
        "\(action.userDefaultsKey)_list"
    }
}
