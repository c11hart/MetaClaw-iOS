import Contacts
import CoreLocation
import EventKit
import Foundation
import Testing
@testable import MetaClaw

// MARK: - No popup that cannot appear

/// `requestWhenInUseAuthorization` is a no-op once the user has decided, and
/// iOS shows no prompt at all to an app in the background — so "allow it in
/// the popup" was a promise the app could only keep in one state out of four.
@MainActor
struct LocationAccessRefusalPortTests {

    private typealias S = DeviceActionsService

    @Test func authorizedIsNoRefusal() {
        for status in [CLAuthorizationStatus.authorizedWhenInUse, .authorizedAlways] {
            for background in [false, true] {
                #expect(S.locationAccessRefusal(status, inBackground: background) == nil)
            }
        }
    }

    @Test func deniedAndRestrictedPointAtSettingsAndRaiseNoPrompt() throws {
        for status in [CLAuthorizationStatus.denied, .restricted] {
            for background in [false, true] {
                let refusal = try #require(S.locationAccessRefusal(status, inBackground: background))
                #expect(refusal.text == S.locationOffText)
                #expect(!refusal.raisesPrompt)
                #expect(!refusal.text.localizedCaseInsensitiveContains("popup"))
                #expect(refusal.text.contains("Settings"))
            }
        }
    }

    @Test func undecidedPromptsOnlyWhereSomeoneCanAnswer() throws {
        let foreground = try #require(S.locationAccessRefusal(.notDetermined, inBackground: false))
        #expect(foreground.raisesPrompt)

        let pocketed = try #require(S.locationAccessRefusal(.notDetermined, inBackground: true))
        #expect(!pocketed.raisesPrompt)
        #expect(pocketed.text.contains("MetaClaw open on your phone"))
    }

    @Test func everyRefusalOpensWithLocationAccessAndReadsAsAFailure() throws {
        for status in [CLAuthorizationStatus.notDetermined, .denied, .restricted] {
            for background in [false, true] {
                let refusal = try #require(S.locationAccessRefusal(status, inBackground: background))
                #expect(refusal.text.hasPrefix("Location access"), "\(refusal.text)")
                #expect(!refusal.text.localizedCaseInsensitiveContains("popup"))
                #expect(DeviceActionsService.resultIsFailure(refusal.text), "\(refusal.text)")
            }
        }
    }
}

// MARK: - An approximate fix is not a street

/// With Precise Location off, CoreLocation displaces every fix by kilometres
/// on purpose, and the reverse geocode of that point names a street the user
/// is not on. The answer goes to the model as fact.
@MainActor
struct ApproximateLocationPortTests {

    private typealias D = DeviceActionsService

    private let austin = D.GeocodedPlace(name: "1204 Oak Street", city: "Austin", region: "Texas")

    @Test func thePrecisionTable() {
        #expect(D.fixPrecision(horizontalAccuracy: 5, accuracyAuthorization: .fullAccuracy) == .precise)
        #expect(D.fixPrecision(horizontalAccuracy: 500, accuracyAuthorization: .fullAccuracy) == .precise)
        #expect(D.fixPrecision(horizontalAccuracy: 1200, accuracyAuthorization: .fullAccuracy)
                == .coarse(metres: 1200))
        #expect(D.fixPrecision(horizontalAccuracy: -1, accuracyAuthorization: .fullAccuracy)
                == .coarse(metres: nil))
        // Precise Location off decides it whatever the fix claims.
        #expect(D.fixPrecision(horizontalAccuracy: 10, accuracyAuthorization: .reducedAccuracy)
                == .preciseLocationOff)
        #expect(D.fixPrecision(horizontalAccuracy: 3000, accuracyAuthorization: .reducedAccuracy)
                == .preciseLocationOff)
    }

    @Test func aPreciseFixReadsExactlyAsBefore() {
        #expect(D.currentLocationText(place: austin, latitude: 30.2672, longitude: -97.7431, precision: .precise)
                == "Current location: 1204 Oak Street, Austin, Texas")
        #expect(D.currentLocationText(place: nil, latitude: 30.26721, longitude: -97.74306, precision: .precise)
                == "Current location: (30.2672, -97.7431)")
        let shortOnly = D.GeocodedPlace(name: "Cafe", shortAddress: "1 Main St, Austin")
        #expect(D.currentLocationText(place: shortOnly, latitude: 0, longitude: 0, precision: .precise)
                == "Current location: Cafe, 1 Main St, Austin")
    }

    @Test func withPreciseLocationOffOnlyTheTownIsNamedAndItSaysWhy() {
        let text = D.currentLocationText(
            place: austin, latitude: 30.2672, longitude: -97.7431, precision: .preciseLocationOff)
        #expect(!text.contains("Oak Street"), "\(text)")
        #expect(text.hasPrefix("Current location: approximately Austin, Texas"), "\(text)")
        #expect(text.contains("Precise Location is off"))
        // Still an answer, never a refusal.
        #expect(!DeviceActionsService.resultIsFailure(text))
    }

    @Test func aPoorFixUnderFullAccuracyIsApproximateToo() {
        let text = D.currentLocationText(
            place: austin, latitude: 30.2672, longitude: -97.7431, precision: .coarse(metres: 1200))
        #expect(!text.contains("Oak Street"), "\(text)")
        #expect(text.contains("approximately Austin, Texas"))
        #expect(text.contains("about 1.2 km"), "\(text)")
        #expect(!DeviceActionsService.resultIsFailure(text))

        let unknown = D.currentLocationText(place: austin, latitude: 0, longitude: 0, precision: .coarse(metres: nil))
        #expect(!unknown.contains("Oak Street"))
        #expect(!unknown.contains("-1"), "\(unknown)")
    }

    @Test func anApproximateFixWithNoTownFallsBackToARoundedCoordinate() {
        // Four places is about ten metres — false precision for a fuzzed fix.
        let text = D.currentLocationText(
            place: nil, latitude: 30.26721, longitude: -97.74306, precision: .preciseLocationOff)
        #expect(text.contains("(30.27, -97.74)"), "\(text)")
        #expect(!text.contains("30.2672"))
        // A place NAME is where the displaced point landed, not a town.
        let nameOnly = D.GeocodedPlace(name: "Starbucks")
        #expect(!D.currentLocationText(place: nameOnly, latitude: 1, longitude: 1, precision: .preciseLocationOff)
            .contains("Starbucks"))
    }

    @Test func theDistanceWording() {
        #expect(D.distanceText(metres: 349.6) == "350 m")
        #expect(D.distanceText(metres: 1234) == "1.2 km")
    }
}

// MARK: - A pocketed location read

/// The app holds When-In-Use only and keeps running with the phone locked
/// through a hands-free turn; CoreLocation will not start a fix for it there.
/// The user heard "kCLErrorDomain error 1", and the model retold it as a
/// denied permission while Settings showed it allowed.
@MainActor
struct BackgroundLocationPortTests {

    private typealias S = DeviceActionsService

    @Test func aBackgroundFailureUnderWhenInUseSaysWhyAndStillFails() {
        for code in [CLError.Code.denied, .locationUnknown] {
            let text = S.locationFailureText(
                CLError(code), authorization: .authorizedWhenInUse, inBackground: true)
            #expect(text.hasPrefix("Could not get your location while MetaClaw isn't on screen"), "\(code)")
            #expect(!text.contains("kCLErrorDomain"))
            #expect(DeviceActionsService.resultIsFailure(text))
        }
    }

    @Test func otherFailuresKeepTheirOwnWords() {
        // In the foreground the failure is a real one, and says so as before.
        let foreground = S.locationFailureText(
            CLError(.locationUnknown), authorization: .authorizedWhenInUse, inBackground: false)
        #expect(foreground.hasPrefix("Could not determine location: "))
        // Always-authorization can locate in the background; not this case.
        let always = S.locationFailureText(
            CLError(.locationUnknown), authorization: .authorizedAlways, inBackground: true)
        #expect(always.hasPrefix("Could not determine location: "))
        // A real revocation is named as one, even from the background.
        let revoked = S.locationFailureText(CLError(.denied), authorization: .denied, inBackground: true)
        #expect(revoked == S.locationOffText)
        #expect(DeviceActionsService.resultIsFailure(revoked))
    }

    @Test func thePocketedWaitIsShorterAndNothingElseIs() {
        #expect(S.locationWait(standard: 12, background: 6, inBackground: true, authorization: .authorizedWhenInUse) == 6)
        #expect(S.locationWait(standard: 12, background: 6, inBackground: false, authorization: .authorizedWhenInUse) == 12)
        // Always can locate in the background.
        #expect(S.locationWait(standard: 12, background: 6, inBackground: true, authorization: .authorizedAlways) == 12)
        // Never longer than the standard wait.
        #expect(S.locationWait(standard: 2, background: 6, inBackground: true, authorization: .authorizedWhenInUse) == 2)
    }

    @Test func aSearchWithoutAFixIsNotCalledNearby() {
        let unlocated = S.placeSearchLead(query: "coffee", located: false)
        #expect(!unlocated.localizedCaseInsensitiveContains("nearby"))
        #expect(unlocated.hasPrefix("Results for \"coffee\""))
        #expect(!DeviceActionsService.resultIsFailure(unlocated))

        #expect(S.placeSearchLead(query: "coffee", located: true) == "Nearby results for \"coffee\":")
    }
}

// MARK: - A refused Reminders grant is named as one

/// The request's answer was discarded, so with Reminders off the save ran
/// against no default list and the user heard EventKit's missing-calendar
/// error instead of which switch to turn on.
@MainActor
struct RemindersAccessPortTests {

    @Test func accessMeansNoRefusal() {
        #expect(DeviceActionsService.remindersAccessRefusal(granted: true, status: .fullAccess) == nil)
        #expect(DeviceActionsService.remindersAccessRefusal(granted: true, status: .notDetermined) == nil)
        // A request that threw while access was actually held.
        #expect(DeviceActionsService.remindersAccessRefusal(granted: false, status: .fullAccess) == nil)
    }

    @Test func aRefusalNamesThePermissionAndReadsAsAFailure() throws {
        for status in [EKAuthorizationStatus.denied, .restricted, .notDetermined] {
            let text = try #require(DeviceActionsService.remindersAccessRefusal(granted: false, status: status))
            #expect(text.contains("Reminders access"), "\(status.rawValue): \(text)")
            #expect(!text.hasPrefix("Failed to create reminder"))
            // reminder_create is an action-only turn: a refusal that did not
            // classify would be confirmed to the user as a reminder filed.
            #expect(DeviceActionsService.resultIsFailure(text), "\(text)")
        }
        let off = try #require(DeviceActionsService.remindersAccessRefusal(granted: false, status: .denied))
        #expect(off.contains("Settings"))
    }
}

// MARK: - Limited Contacts access

/// iOS 18's "Select Contacts" shares some people and not others. It was read
/// as no access at all, and a miss under it was reported as the address book
/// having nobody by that name.
@MainActor
struct LimitedContactsPortTests {

    @Test func limitedAccessIsAccess() {
        #expect(DeviceActionsService.contactsReadable(.authorized))
        #expect(DeviceActionsService.contactsReadable(.limited))
        #expect(!DeviceActionsService.contactsReadable(.denied))
        #expect(!DeviceActionsService.contactsReadable(.restricted))
        #expect(!DeviceActionsService.contactsReadable(.notDetermined))
    }

    @Test func aMissUnderLimitedAccessSaysWhatWasSearched() {
        let limited = DeviceActionsService.contactMissText(matching: "Sarah", limitedAccess: true)
        #expect(!limited.contains("No contacts found"))
        #expect(limited.contains("shared with MetaClaw"))
        #expect(limited.contains("Settings"))
        #expect(!DeviceActionsService.resultIsFailure(limited))

        // A genuine miss under full access is unchanged.
        #expect(DeviceActionsService.contactMissText(matching: "Sarah", limitedAccess: false)
                == "No contacts found matching \"Sarah\".")
    }
}

// MARK: - A birthday without a year

/// `Calendar.date(from:)` fills a missing year with year 1, so a year-less
/// birthday — common in imported contacts — was read out as "March 14, 1",
/// and 29 February as 1 March, year 1 being no leap year.
@MainActor
struct BirthdayTextPortTests {

    private let enUS = Locale(identifier: "en_US")

    @Test func aBirthdayWithoutAYearHasNoYearOne() {
        #expect(DeviceActionsService.birthdayText(DateComponents(month: 3, day: 14), locale: enUS) == "March 14")
        #expect(DeviceActionsService.birthdayText(DateComponents(month: 2, day: 29), locale: enUS) == "February 29")
    }

    @Test func aYearIsKeptInTheLongStyle() {
        #expect(DeviceActionsService.birthdayText(DateComponents(year: 1815, month: 12, day: 10), locale: enUS)
                == "December 10, 1815")
    }

    @Test func noMonthAndDayMeansNoLine() {
        #expect(DeviceActionsService.birthdayText(DateComponents(year: 1990)) == nil)
        #expect(DeviceActionsService.birthdayText(DateComponents(month: 3)) == nil)
    }
}

// MARK: - The privacy manifest

/// The test bundle is hosted by the app, so `Bundle.main` is the bundle the
/// manifest ships in — the one Xcode's privacy report and App Store Connect
/// read.
@MainActor
struct PrivacyManifestPortTests {

    private func manifest() throws -> [String: Any] {
        let url = try #require(Bundle.main.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"))
        let data = try Data(contentsOf: url)
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
        return try #require(plist as? [String: Any])
    }

    private func reasons(_ manifest: [String: Any]) -> [String: [String]] {
        let entries = manifest["NSPrivacyAccessedAPITypes"] as? [[String: Any]] ?? []
        var byType: [String: [String]] = [:]
        for entry in entries {
            if let type = entry["NSPrivacyAccessedAPIType"] as? String {
                byType[type] = entry["NSPrivacyAccessedAPITypeReasons"] as? [String] ?? []
            }
        }
        return byType
    }

    /// MWDATCore imports `mach_absolute_time` and calls `systemUptime`, and
    /// MWDATCamera imports `mach_absolute_time`. The SDK ships no manifest of
    /// its own, so without this entry the upload is refused with ITMS-91053.
    @Test func theBootTimeClockTheGlassesSDKReadsIsDeclared() throws {
        let declared = try reasons(manifest())
        #expect(declared["NSPrivacyAccessedAPICategorySystemBootTime"] == ["35F9.1"])
    }

    /// The two entries that were already here serve the same SDK — and the
    /// file-timestamp one ONLY the SDK (stat, fstat and
    /// NSURLContentModificationDateKey in MWDATCore), so it looks unused from
    /// the app's own Swift and is not.
    @Test func theExistingRequiredReasonsAreKept() throws {
        let declared = try reasons(manifest())
        #expect(declared["NSPrivacyAccessedAPICategoryUserDefaults"] == ["CA92.1"])
        #expect(declared["NSPrivacyAccessedAPICategoryFileTimestamp"] == ["C617.1"])
    }

    /// With Precise Location off, `location_current` sends the town or a
    /// two-decimal coordinate, which is coarse location by Apple's definition.
    @Test func coarseLocationIsDeclaredBesidePrecise() throws {
        let entries = try manifest()["NSPrivacyCollectedDataTypes"] as? [[String: Any]] ?? []
        let collected = entries.compactMap { $0["NSPrivacyCollectedDataType"] as? String }
        #expect(collected.contains("NSPrivacyCollectedDataTypePreciseLocation"))
        #expect(collected.contains("NSPrivacyCollectedDataTypeCoarseLocation"))
    }
}
