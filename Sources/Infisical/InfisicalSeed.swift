import Foundation

/// A setting the app writes to Infisical through a save path of its own.
/// Every edit made while Infisical is connected writes through, so Infisical
/// can be missing the setting but never needs a copy from Push:  Push asks the
/// owner to save only when Infisical is missing it, and the owner reads this
/// Mac's value when it runs (HH-271).
struct InfisicalSeedOwner {
    /// Saves this Mac's current value through the setting's own path.
    let save: @MainActor () -> Void
}

/// Why Push stopped.  The payloads are text, so the error stays `Equatable`.
enum InfisicalSeedError: Error, Equatable {
    /// Push could not show that it read what Infisical holds, so it seeded
    /// nothing.  `sentCurrentValues` of the three settings in step 1 had
    /// already gone out.
    case couldNotRead(sentCurrentValues: Int)
    /// A write or check failed after `done` (a `Result.summary`) had gone out.
    case stopped(done: String, reason: String)
}

/// The Advanced tab's Push Current Values (HH-271).  It seeds what Infisical
/// is missing, and overwrites only the three settings in step 1.
///
/// 1. Active Refresh, CPU Above and the alert's minutes (`refreshInterval`,
///    `alertThresholdPercent`, `alertSustainedMinutes`) go first, with this
///    Mac's values, which the caller read before Push awaits anything.  A
///    Settings window edit of them does not write through (it arrives in
///    `HogStore.defaultsChanged`; HH-272), so Push is how one reaches
///    Infisical, and a refresh landing during any await would reset it first.
///    Each goes only when the cached copy of Infisical holds something else,
///    and only when that cache came from a fetch:  before a first fetch, this
///    Mac's values are not edits, and the first refresh replaces them.  One
///    that was not sent is checked again in step 3.
/// 2. Push refreshes and shows that this refresh fetched.  Until then
///    "missing" means nothing, because an empty or stale cache can make a
///    setting Infisical holds look missing.
/// 3. A setting Infisical holds is left alone.  A missing setting the app
///    writes itself goes to that setting's own writer, so Push holds no copy of
///    it.  The retention, SSH host and step writers each finish an older save
///    before a newer one, so the latest save wins.  Any other missing setting
///    gets this Mac's local value where the app keeps one (the cleaning
///    regimen's), else its shipped default.
///
/// There is no closing refresh:  `InfisicalSettings.set` already updates the
/// cache, and a refresh overlapping a handed-off save could put an older value
/// back in it.
@MainActor
enum InfisicalSeed {
    struct Result: Equatable {
        /// Step 1 settings sent with this Mac's values.
        var sent = 0
        /// Missing settings handed to their own writers.
        var handedOff = 0
        /// Missing settings written with this Mac's local value or the shipped default.
        var seeded = 0
        /// Settings Infisical already held, left unchanged.
        var leftAlone = 0

        var didSomething: Bool { sent + handedOff + seeded > 0 }

        /// What the Advanced tab shows.  Sentence gaps are a real U+00A0 and a space.
        var summary: String {
            var sentences: [String] = []
            if sent > 0 {
                sentences.append(sent == 1
                    ? "Sent this Mac's value for 1 setting."
                    : "Sent this Mac's values for \(sent) settings.")
            }
            if seeded > 0 {
                sentences.append(seeded == 1
                    ? "Seeded 1 missing setting."
                    : "Seeded \(seeded) missing settings.")
            }
            if handedOff > 0 {
                sentences.append(handedOff == 1
                    ? "1 missing setting is saving with this Mac's value."
                    : "\(handedOff) missing settings are saving with this Mac's values.")
            }
            if sentences.isEmpty {
                return "Infisical already holds every setting, so nothing was pushed."
            }
            if leftAlone > 0 {
                sentences.append(leftAlone == 1
                    ? "1 setting Infisical already holds was left alone."
                    : "\(leftAlone) settings Infisical already holds were left alone.")
            }
            return sentences.joined(separator: "\u{00A0} ")
        }
    }

    /// - Parameters:
    ///   - currentValues: the three step 1 settings, already read, in the form
    ///     their writer sends.
    ///   - owners: every other setting the app writes itself.
    ///   - localFallbacks: read when Push reaches a missing setting with no
    ///     owner:  this Mac's value for the settings the app falls back to
    ///     locally while Infisical is missing them.  Used only to seed a missing
    ///     setting, never over one Infisical holds.
    static func push(
        infisical: InfisicalSettings,
        currentValues: [String: String],
        owners: [String: InfisicalSeedOwner],
        localFallbacks: @MainActor () -> [String: String] = { [:] },
        expectedGeneration: UUID
    ) async throws -> Result {
        guard infisical.connectionGeneration == expectedGeneration else { throw InfisicalError.configurationChanged }
        var result = Result()
        do {
            // Step 1, only against a cache a fetch filled:  `refresh` and
            // `saveConfiguration` set `lastRefresh` after replacing the cache,
            // and `clearCredential` resets it with a new generation.
            var sentFirst = Set<String>()
            if infisical.lastRefresh != nil {
                let known = infisical.snapshot.values
                for key in InfisicalKey.allNonSecret {
                    guard let value = currentValues[key] else { continue }
                    if let held = known[key], sameValue(held, value) { continue }
                    try await infisical.set(value, forKey: key, expectedGeneration: expectedGeneration)
                    sentFirst.insert(key)
                    result.sent += 1
                }
            }

            // Step 2.
            guard try await readInfisical(infisical, expectedGeneration: expectedGeneration) else {
                throw InfisicalSeedError.couldNotRead(sentCurrentValues: result.sent)
            }

            // Step 3.  A step 1 setting that matched the cache is checked again
            // here, because the read can show it missing after all.
            for key in InfisicalKey.allNonSecret where !sentFirst.contains(key) {
                guard infisical.connectionGeneration == expectedGeneration else { throw InfisicalError.configurationChanged }
                // The live cache, not a copy taken at the read:  a setting
                // written since then is held now too.
                if infisical.snapshot.values[key] != nil {
                    result.leftAlone += 1
                } else if let value = currentValues[key] {
                    // A step 1 setting Infisical is missing.
                    try await infisical.set(value, forKey: key, expectedGeneration: expectedGeneration)
                    result.sent += 1
                } else if let owner = owners[key] {
                    owner.save()
                    result.handedOff += 1
                } else if let value = localFallbacks()[key] ?? InfisicalDefaults.values[key] {
                    try await infisical.set(value, forKey: key, expectedGeneration: expectedGeneration)
                    result.seeded += 1
                }
            }
            return result
        } catch let error as InfisicalSeedError {
            throw error
        } catch {
            // The notice says what already went out, so a failure does not read as if nothing happened.
            guard result.didSomething else { throw error }
            throw InfisicalSeedError.stopped(done: result.summary, reason: InfisicalSettings.safeMessage(for: error))
        }
    }

    /// The Advanced tab's message when Push throws.
    static func failureMessage(for error: Error) -> String {
        guard let seedError = error as? InfisicalSeedError else {
            return "Push failed: \(InfisicalSettings.safeMessage(for: error))"
        }
        switch seedError {
        case .stopped(let done, let reason):
            let stop = reason.hasSuffix(".") ? reason : reason + "."
            return "Push stopped: \(stop)\u{00A0} \(done)"
        case .couldNotRead(let sent):
            switch sent {
            case 0:
                return "Push failed: Infisical could not be read, so nothing was pushed."
            case 1:
                return "Sent this Mac's value for 1 setting, then Infisical could not be read, so no missing setting was seeded."
            default:
                return "Sent this Mac's values for \(sent) settings, then Infisical could not be read, so no missing setting was seeded."
            }
        }
    }

    /// The store writes `300.0` where Infisical may hold `300`.
    static func sameValue(_ held: String, _ current: String) -> Bool {
        if held == current { return true }
        guard let a = Double(held), let b = Double(current) else { return false }
        return a == b
    }

    /// Refreshes, then shows that this refresh fetched:  the same connection,
    /// `lastRefresh` moved, and no error.  `refresh()` returns at once while
    /// another refresh or a credential save is running, so those are waited out
    /// first (at most ten seconds).
    private static func readInfisical(_ infisical: InfisicalSettings, expectedGeneration: UUID) async throws -> Bool {
        for _ in 0..<200 where infisical.isRefreshing || infisical.isSaving {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let before = infisical.lastRefresh
        await infisical.refresh()
        guard infisical.connectionGeneration == expectedGeneration else { throw InfisicalError.configurationChanged }
        guard let after = infisical.lastRefresh, after != before, infisical.lastError == nil else { return false }
        return true
    }
}
