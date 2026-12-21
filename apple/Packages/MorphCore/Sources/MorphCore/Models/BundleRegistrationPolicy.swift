import Foundation

/// Tracks which signed `.app` bundle version/path was last registered with macOS LaunchServices so
/// updated builds re-register once on launch and refresh Finder/Dock icon metadata automatically.
public enum BundleRegistrationPolicy: Sendable {
    public static let productionMacBundleIdentifier = "ai.anymorph.morphcode"

    private static let disallowedBuildPathMarkers = [
        "/.worktrees/",
        "/.derived-",
        "/deriveddata/",
        "/build/products/",
        "/pending-update/",
        "/.morphcode/workspaces/",
        "/.morph-code/workspaces/",
    ]

    /// Returns `true` only for installed production `.app` bundles (e.g. `/Applications/Morph.app` or
    /// `~/Applications/Morph.app`). Rejects `.dev` bundle IDs and worktree / DerivedData / temporary /
    /// staging build paths so development or QA builds never hijack macOS LaunchServices or Notification Center.
    public static func isEligibleAppBundle(
        bundlePath: String,
        bundleIdentifier: String? = nil
    ) -> Bool {
        let trimmedPath = bundlePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedPath.hasSuffix(".app") else { return false }

        if let rawId = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawId.isEmpty,
           rawId.lowercased().hasSuffix(".dev") {
            return false
        }

        let normalized = URL(fileURLWithPath: trimmedPath).standardizedFileURL.path
        let lower = normalized.lowercased()
        if disallowedBuildPathMarkers.contains(where: { lower.contains($0) }) {
            return false
        }
        if lower.hasPrefix("/tmp/")
            || lower.hasPrefix("/private/tmp/")
            || lower.hasPrefix("/var/folders/")
            || lower.hasPrefix("/private/var/folders/") {
            return false
        }

        if normalized.hasPrefix("/Applications/") {
            return true
        }
        let components = normalized.split(separator: "/")
        if components.count >= 4, components[0] == "Users", components[2] == "Applications" {
            return true
        }
        return false
    }

    public static func buildFingerprint(
        version: String?,
        build: String?,
        bundlePath: String,
        bundleIdentifier: String? = nil
    ) -> String? {
        let trimmedPath = bundlePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isEligibleAppBundle(bundlePath: trimmedPath, bundleIdentifier: bundleIdentifier) else {
            return nil
        }

        let trimmedVersion = version?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedBuild = build?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmedVersion.isEmpty || !trimmedBuild.isEmpty else { return nil }

        return "\(trimmedVersion)(\(trimmedBuild))@\(trimmedPath)"
    }

    public static func shouldRegister(
        lastFingerprint: String?,
        currentFingerprint: String?
    ) -> Bool {
        guard let currentFingerprint, !currentFingerprint.isEmpty else { return false }
        return lastFingerprint != currentFingerprint
    }
}
