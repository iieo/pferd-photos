import Foundation
@testable import PhotosApp
import Testing

struct BackgroundTests {
    @Test func namesOnlyBrakesThatAreTrue() {
        #expect(BackgroundBrake.all(.init()).isEmpty)
        #expect(BackgroundBrake.all(.init(refresh: .denied, pause: .onlyWifi)) == [.refreshOff, .onlyWifi])
        #expect(BackgroundBrake.all(.init(access: .limited, pause: .noConnection)) == [.chosenPhotosOnly, .noConnection])
        #expect(BackgroundBrake.all(.init(refresh: .restricted)) == [.refreshRestricted])
    }

    @Test func lowPowerModeIsNotTakenForTheSwitch() {
        #expect(BackgroundBrake.all(.init(refresh: .denied, isLowPower: true, pause: .lowPower)) == [.lowPower])
        #expect(BackgroundBrake.all(.init(refresh: .denied, isLowPower: true, ignoresLowPower: true)).isEmpty)
    }

    @Test func keepsASmallStockOnAFullDevice() {
        #expect(BackgroundPlan.room(free: 2 << 30) == .init(files: 40, bytes: 400 << 20))
        #expect(BackgroundPlan.room(free: 20 << 30) == .init(files: 100, bytes: 1 << 30))
    }

    @Test func makesPartsReadyOnlyWhileThereIsTime() {
        #expect(BackgroundPlan.hasTime(forNext: .zero, left: .seconds(3)))
        #expect(BackgroundPlan.hasTime(forNext: .seconds(4), left: .seconds(9)))
        #expect(!BackgroundPlan.hasTime(forNext: .seconds(5), left: .seconds(9)))
        #expect(!BackgroundPlan.hasTime(forNext: .zero, left: .milliseconds(500)))
        #expect(!BackgroundPlan.hasTime(forNext: .zero, left: .seconds(-1)))
    }

    @Test func progressMovesWithALongVideoAndEndsOnlyWithNothingLeft() {
        #expect(BackgroundPlan.progress(atStart: 10, left: 10, queueSent: 0, queueTotal: 0) == 0)
        #expect(BackgroundPlan.progress(atStart: 10, left: 5, queueSent: 1, queueTotal: 2) == 0.55)
        #expect(BackgroundPlan.progress(atStart: 10, left: 1, queueSent: 2, queueTotal: 2) < 1)
        #expect(BackgroundPlan.progress(atStart: 10, left: 0, queueSent: 0, queueTotal: 0) == 1)
        // Photos that were taken meanwhile.
        #expect(BackgroundPlan.progress(atStart: 10, left: 15, queueSent: 0, queueTotal: 0) == 0)
    }
}
