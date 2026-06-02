import Foundation

/// Resolves the `Pulse_PulseCore.bundle` resource bundle shipped inside
/// the host .app. We cannot use SPM's auto-generated `Bundle.module`:
/// the variant emitted by the current toolchain for our executable
/// build only probes `Bundle.main.bundleURL/<name>.bundle` plus a
/// hardcoded `/Users/runner/…` CI build path. Neither exists inside a
/// shipped .app (resources live under `Contents/Resources/`), so the
/// accessor's closure fires `fatalError("could not load resource
/// bundle")` inside `Migrator.bundled()`'s dispatch_once and crashes
/// the process before `AppDelegate.init()` returns. dev-latest build
/// 111 shipped with exactly that crash.
///
/// This helper probes the right places in the right order:
///
///   1. `Bundle.main.resourceURL` — the .app's `Contents/Resources/`
///      directory, the canonical home per Apple's bundle conventions.
///      This is where `scripts/package.sh` drops the SPM output.
///   2. `Bundle(for: BundleFinder.self).resourceURL` — when the host
///      is a framework rather than a flat .app. Rare for us, free to
///      include as defense-in-depth.
///   3. `Bundle.main.bundleURL` — for `swift run` / `swift test` on
///      Linux or when the test binary is a flat executable (not a
///      .xctest bundle). The resource bundle is a sibling of the binary
///      so `bundleURL` IS the containing directory in that case.
///   4. `Bundle.main.bundleURL.deletingLastPathComponent()` — for
///      `swift test` on macOS arm64, where the test binary is packaged
///      inside a `.xctest` bundle. `Bundle.main.bundleURL` therefore
///      points at the `.xctest` bundle itself, and the resource bundle
///      lives one level up (as a sibling of the `.xctest` bundle in
///      the `.build/debug/` directory). Without this candidate, every
///      nightly CI run fatally crashes here because the three paths
///      above all resolve inside the `.xctest` bundle, not beside it.
enum PulseCoreResources {

    /// Singleton `Bundle` holding this target's resources (SQL
    /// migrations). Evaluated lazily; subsequent calls are free.
    static let bundle: Bundle = {
        let bundleName = "Pulse_PulseCore"
        let candidates: [URL?] = [
            Bundle.main.resourceURL,
            Bundle(for: BundleFinder.self).resourceURL,
            Bundle.main.bundleURL,
            Bundle.main.bundleURL.deletingLastPathComponent()
        ]
        for candidate in candidates {
            guard let url = candidate?.appendingPathComponent(bundleName + ".bundle") else {
                continue
            }
            if let bundle = Bundle(url: url) {
                return bundle
            }
        }
        fatalError("PulseCoreResources: could not locate \(bundleName).bundle under any known candidate path")
    }()

    /// Anchor class used by `Bundle(for:)` above. Scoped to this file
    /// so nothing outside the accessor can accidentally pin resource
    /// lookups to this target.
    private final class BundleFinder {}
}

public extension Bundle {
    /// Stable accessor for PulseCore's resource bundle. Prefer this
    /// over `Bundle.module` — see `PulseCoreResources` header comment
    /// for why the auto-generated accessor crashes in shipped .apps.
    static var pulseCore: Bundle { PulseCoreResources.bundle }
}
