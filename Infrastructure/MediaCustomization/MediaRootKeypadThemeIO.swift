// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// `KeypadThemeIO` adapter that resolves its authorized `Library` root from a
/// caller-supplied provider on every access.
///
/// The passcode keypad engine is constructed once, but the authorized root can
/// only be known after a SystemAccess backend grants it. This adapter keeps the
/// engine's transaction behaviour untouched: every call delegates to
/// `AuthorizedKeypadThemeIO` built from the currently authorized root.
///
/// Resolution never falls back to a readable sandbox directory. When no
/// authorized root is available the adapter throws and the engine surfaces the
/// real failure. Because the root is resolved per access, a transaction can
/// never continue against a root whose authorization was revoked.
public final class MediaRootKeypadThemeIO: KeypadThemeIO, @unchecked Sendable {
    private let resolve: @Sendable () throws -> MediaAuthorizedRoot

    public init(resolve: @escaping @Sendable () throws -> MediaAuthorizedRoot) {
        self.resolve = resolve
    }

    private func resolvedIO() throws -> AuthorizedKeypadThemeIO {
        AuthorizedKeypadThemeIO(authorizedLibraryRoot: try resolve())
    }

    /// Empty until an authorized root is resolved. Every engine entry point calls
    /// `prepareAccess()` first, which throws when authorization is unavailable.
    public var libraryRootPath: String {
        (try? resolvedIO())?.libraryRootPath ?? ""
    }

    public func prepareAccess() throws {
        try resolvedIO().prepareAccess()
    }

    public func node(at path: String) throws -> KeypadThemeNode? {
        try resolvedIO().node(at: path)
    }

    public func children(of directory: String, limit: Int) throws -> [String] {
        try resolvedIO().children(of: directory, limit: limit)
    }

    public func read(_ path: String, limit: Int) throws -> Data {
        try resolvedIO().read(path, limit: limit)
    }

    public func writeExisting(_ path: String, data: Data) throws {
        try resolvedIO().writeExisting(path, data: data)
    }
}
