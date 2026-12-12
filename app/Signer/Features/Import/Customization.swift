import Foundation
import UIKit
import UniformTypeIdentifiers

/// Everything the user can change before signing. Codable so it's kept with
/// the app and re-applied when refreshing.
struct Customization: Codable, Hashable {
    var customName = ""
    var customBundleId = ""
    var customVersion = ""
    var customBuild = ""
    var removeExtensions = false
    var fileSharing = false
    var allowAllDevices = false
    var minimumOS = ""
    var promotion = false
    var gameMode = false
    var increasedMemoryLimit = false
    var extendedVirtualAddressing = false
    var plistEdits: [PlistEditDraft] = []
    var tweaks: [TweakFile] = []
    var hasCustomIcon = false
    /// Optional so settings saved before this option existed still decode.
    var shareMainAppId: Bool?
    /// Sign without adding ".<team ID>" to the bundle ID. Optional for old saves.
    var exactBundleId: Bool?
    /// Keep the bundle ID in the app but register the App ID with the team ID
    /// added (how some other tools sign). Optional for old saves.
    var keepInfoBundleId: Bool?
    /// Imported certificate to sign with instead of the Apple ID (CertificateStore ID).
    var certificateId: String?
    // Optional so settings saved before these existed still decode.
    var removeWatchApp: Bool?
    /// Extension paths (ExtensionInfo.path) to delete.
    var removedExtensions: [String]?
    var stripGroupsICloud: Bool?
    var unlockOrientations: Bool?
    /// "Light" or "Dark"; nil follows the system.
    var appearance: String?
    var disableLiquidGlass: Bool?
    var namePrefix: String?
    var nameSuffix: String?

    /// Non-optional views of the options above, for bindings.
    var removeWatch: Bool { get { removeWatchApp ?? false } set { removeWatchApp = newValue } }
    var stripGroups: Bool { get { stripGroupsICloud ?? false } set { stripGroupsICloud = newValue } }
    var allOrientations: Bool { get { unlockOrientations ?? false } set { unlockOrientations = newValue } }
    var classicLook: Bool { get { disableLiquidGlass ?? false } set { disableLiquidGlass = newValue } }
    var prefix: String { get { namePrefix ?? "" } set { namePrefix = newValue } }
    var suffix: String { get { nameSuffix ?? "" } set { nameSuffix = newValue } }
    var appearanceMode: String { get { appearance ?? "" } set { appearance = newValue.isEmpty ? nil : newValue } }

    func keeps(_ ext: ExtensionInfo) -> Bool { !(removedExtensions ?? []).contains(ext.path) }

    mutating func setKeeps(_ ext: ExtensionInfo, _ keep: Bool) {
        var removed = Set(removedExtensions ?? [])
        if keep { removed.remove(ext.path) } else { removed.insert(ext.path) }
        removedExtensions = removed.isEmpty ? nil : removed.sorted()
    }

    enum BundleIdMode: Hashable, CaseIterable, Identifiable {
        case addTeamId, exact, exactTeamAppId
        var id: Self { self }

        var title: String {
            switch self {
            case .addTeamId: "Add team ID"
            case .exact: "Keep exact"
            case .exactTeamAppId: "Keep exact, team App ID"
            }
        }
    }

    var bundleIdMode: BundleIdMode {
        get {
            if exactBundleId == true { return .exact }
            return keepInfoBundleId == true ? .exactTeamAppId : .addTeamId
        }
        set {
            exactBundleId = newValue == .exact
            keepInfoBundleId = newValue == .exactTeamAppId
        }
    }

    enum ExtensionMode: Hashable, CaseIterable, Identifiable {
        case keep, keepSharedAppId, remove
        var id: Self { self }

        var title: String {
            switch self {
            case .keep: "Keep"
            case .keepSharedAppId: "Keep, use main App ID"
            case .remove: "Remove"
            }
        }
    }

    var extensionMode: ExtensionMode {
        get { removeExtensions ? .remove : (shareMainAppId == true ? .keepSharedAppId : .keep) }
        set {
            removeExtensions = newValue == .remove
            shareMainAppId = newValue == .keepSharedAppId
        }
    }

    var changedCount: Int {
        [customName, customBundleId, customVersion, customBuild, minimumOS].filter { !$0.trimmed.isEmpty }.count
            + [removeExtensions, shareMainAppId == true, bundleIdMode != .addTeamId, fileSharing, allowAllDevices,
               promotion, gameMode,
               increasedMemoryLimit, extendedVirtualAddressing, hasCustomIcon,
               removeWatch, stripGroups, allOrientations, classicLook, appearance != nil,
               !prefix.isEmpty, !suffix.isEmpty].filter { $0 }.count
            + plistEdits.count + tweaks.count + (removedExtensions?.count ?? 0)
    }

    func signOptions(icons: [IconImage], deviceUdid: String?, deviceName: String,
                     certificate: CertificateSigning? = nil) -> SignOptions {
        SignOptions(
            customBundleId: customBundleId.trimmed.nilIfEmpty,
            customName: customName.trimmed.nilIfEmpty,
            removeExtensions: removeExtensions,
            increasedMemoryLimit: increasedMemoryLimit,
            deviceUdid: deviceUdid,
            deviceName: deviceName,
            customVersion: customVersion.trimmed.nilIfEmpty,
            customBuild: customBuild.trimmed.nilIfEmpty,
            iconImages: icons,
            fileSharing: fileSharing,
            allowAllDevices: allowAllDevices,
            minimumOs: minimumOS.trimmed.nilIfEmpty,
            promotion: promotion,
            gameMode: gameMode,
            extendedVirtualAddressing: extendedVirtualAddressing,
            plistEdits: plistEdits.compactMap(\.edit),
            tweakPaths: tweaks.map(\.path),
            shareMainAppId: !removeExtensions && shareMainAppId == true,
            exactBundleId: exactBundleId == true,
            keepInfoBundleId: exactBundleId != true && keepInfoBundleId == true,
            certificate: certificate,
            removeWatchApp: removeWatch,
            removedExtensions: removeExtensions ? [] : (removedExtensions ?? []),
            stripGroupsIcloud: stripGroups,
            unlockOrientations: allOrientations,
            appearance: appearance,
            disableLiquidGlass: classicLook,
            namePrefix: prefix.isEmpty ? nil : prefix,
            nameSuffix: suffix.isEmpty ? nil : suffix)
    }
}

/// One row of the raw Info.plist editor.
struct PlistEditDraft: Codable, Hashable, Identifiable {
    enum Kind: String, Codable, CaseIterable, Identifiable {
        case text = "Text", boolean = "Yes/No", number = "Number", remove = "Remove"
        var id: Self { self }
    }

    var id = UUID()
    var key = ""
    var kind: Kind = .text
    var text = ""
    var flag = true

    var edit: PlistEdit? {
        let key = key.trimmed
        guard !key.isEmpty else { return nil }
        switch kind {
        case .text: return PlistEdit(key: key, value: .text(value: text))
        case .boolean: return PlistEdit(key: key, value: .boolean(value: flag))
        case .remove: return PlistEdit(key: key, value: .remove)
        case .number:
            if let int = Int64(text.trimmed) { return PlistEdit(key: key, value: .integer(value: int)) }
            if let real = Double(text.trimmed) { return PlistEdit(key: key, value: .real(value: real)) }
            return nil
        }
    }
}

/// A tweak copied into Signer's inbox.
struct TweakFile: Codable, Hashable, Identifiable {
    var id: String { path }
    let path: String
    let name: String

    var kind: String {
        switch URL(fileURLWithPath: path).pathExtension.lowercased() {
        case "deb": "Debian package"
        case "dylib": "Dynamic library"
        case "framework": "Framework"
        case "zip": "Zip"
        default: "File"
        }
    }

    static let types: [UTType] = {
        var types: [UTType] = [.zip, .folder, .item]
        for ext in ["dylib", "deb", "framework"] {
            if let type = UTType(filenameExtension: ext) { types.insert(type, at: 0) }
        }
        return types
    }()

    /// Copies a picked file/folder into the inbox so it outlives the picker.
    static func importing(_ url: URL) throws -> TweakFile {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let inbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("SignerTweaks/\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let dest = inbox.appendingPathComponent(url.lastPathComponent)
        try FileManager.default.copyItem(at: url, to: dest)
        return TweakFile(path: dest.path, name: url.lastPathComponent)
    }
}

/// Renders a picked image into the icon files iOS looks for.
enum IconRenderer {
    static let sizes: [(name: String, pixels: CGFloat)] = [
        ("SignerIcon60x60@2x.png", 120),
        ("SignerIcon60x60@3x.png", 180),
        ("SignerIcon76x76@2x~ipad.png", 152),
        ("SignerIcon83.5x83.5@2x~ipad.png", 167),
    ]

    static func images(from source: UIImage) -> [IconImage] {
        sizes.compactMap { size in
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true // app icons can't have transparency
            let rect = CGRect(x: 0, y: 0, width: size.pixels, height: size.pixels)
            let image = UIGraphicsImageRenderer(size: rect.size, format: format).image { ctx in
                UIColor.black.setFill()
                ctx.fill(rect)
                // Aspect-fill, centered.
                let scale = max(rect.width / source.size.width, rect.height / source.size.height)
                let drawn = CGSize(width: source.size.width * scale, height: source.size.height * scale)
                source.draw(in: CGRect(x: (rect.width - drawn.width) / 2, y: (rect.height - drawn.height) / 2,
                                       width: drawn.width, height: drawn.height))
            }
            return image.pngData().map { IconImage(fileName: size.name, png: $0) }
        }
    }
}
