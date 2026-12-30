import Foundation

/// Extra information shown before deleting something. Nothing here blocks a
/// deletion; it only makes sure the risk is visible.
nonisolated enum DeletionSafety {
    /// Returns a warning if `url` is a location that macOS or apps depend on.
    static func warning(
        for url: URL,
        home: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> String? {
        var path = url.standardizedFileURL.path
        let dataVolume = "/System/Volumes/Data"
        if path.hasPrefix(dataVolume + "/") {
            path.removeFirst(dataVolume.count)
        }
        // Compare without regard to case, as the default macOS filesystem does.
        path = path.lowercased()
        let home = home.lowercased()

        func isInside(_ folder: String) -> Bool {
            path.hasPrefix(folder + "/")
        }
        func parentIs(_ folders: [String]) -> Bool {
            folders.contains((path as NSString).deletingLastPathComponent)
        }

        let homeFolders = ["desktop", "documents", "downloads", "library", "movies", "music", "pictures"]
        let standardFolders = [
            "/", "/applications", "/library", "/system", "/users", "/volumes",
            "/private", "/usr", "/bin", "/sbin", "/opt", home
        ] + homeFolders.map { home + "/" + $0 }

        if standardFolders.contains(path) {
            return "This is a standard macOS folder. Deleting it can remove your files or stop your Mac and apps from working."
        }
        if ["/system", "/bin", "/sbin", "/private"].contains(where: isInside)
            || (isInside("/usr") && !isInside("/usr/local")) {
            return "This is part of macOS. Deleting it can stop your Mac from working."
        }
        if path.contains("/library/keychains") {
            return "Keychains hold your saved passwords and certificates."
        }
        let libraries = ["/library", home + "/library"]
        let dataContainers = libraries.flatMap { library in
            ["", "/application support", "/containers", "/group containers", "/preferences"]
                .map { library + $0 }
        }
        if parentIs(dataContainers) {
            return "This may hold an app's settings or data, such as accounts, projects or messages."
        }
        return nil
    }

    /// File types that are really folders whose contents belong together. macOS
    /// only reports some of these while the app that owns them is installed.
    private static let bundleExtensions: Set<String> = [
        "app", "bundle", "framework", "photoslibrary", "musiclibrary", "tvlibrary",
        "fcpbundle", "imovielibrary", "logicx", "sparsebundle",
        "pvm", "macvm", "hdd", "vmwarevm", "utm"
    ]

    /// Returns a warning if `url` is part of something like a virtual machine,
    /// photo library or app, naming the outermost one.
    static func bundleWarning(for url: URL) -> String? {
        var folder = URL(fileURLWithPath: "/", isDirectory: true)
        for component in url.standardizedFileURL.pathComponents.dropFirst().dropLast() {
            folder.appendPathComponent(component, isDirectory: true)
            if bundleExtensions.contains(folder.pathExtension.lowercased())
                || (try? folder.resourceValues(forKeys: [.isPackageKey]))?.isPackage == true {
                return "This is inside “\(component)”. Removing part of it can damage the whole thing."
            }
        }
        return nil
    }

    /// For a file that shares storage with copies of it, the number of bytes
    /// deleting it would actually free. Nil if the file doesn't share storage.
    static func reclaimableBytes(for url: URL) -> Int64? {
        let keys: Set<URLResourceKey> = [
            .isRegularFileKey, .mayShareFileContentKey, .linkCountKey, .totalFileAllocatedSizeKey
        ]
        guard
            let values = try? url.resourceValues(forKeys: keys),
            values.isRegularFile == true
        else { return nil }
        if (values.linkCount ?? 1) > 1 { return 0 }
        guard values.mayShareFileContent == true else { return nil }

        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.forkattr = attrgroup_t(ATTR_CMNEXT_PRIVATESIZE)
        // The reply is a 4-byte length followed by the 8-byte private size.
        var reply = [UInt8](repeating: 0, count: 12)
        let result = reply.withUnsafeMutableBytes { buffer in
            unsafe getattrlist(url.path, &request, buffer.baseAddress, buffer.count, UInt32(FSOPT_ATTR_CMN_EXTENDED))
        }
        guard result == 0 else { return nil }
        let privateBytes = reply.withUnsafeBytes {
            unsafe $0.loadUnaligned(fromByteOffset: 4, as: Int64.self)
        }
        return privateBytes < Int64(values.totalFileAllocatedSize ?? 0) ? privateBytes : nil
    }
}
