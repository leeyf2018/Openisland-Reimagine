import Testing
@testable import OpenIslandApp

struct AntigravityUsageScheduleTests {
    @Test
    func keepsTheHourlyDeadlineAcrossManualChecksAndRetries() {
        let start = ContinuousClock.now
        let firstInterval = start.advanced(by: .seconds(3_600))
        var schedule = AntigravityUsageSchedule(startingAt: start)

        let startupCheck = schedule.advanceIfDue(at: start)
        let earlyRetry = schedule.advanceIfDue(at: start.advanced(by: .seconds(30)))
        let manualCheck = schedule.advanceIfDue(at: start.advanced(by: .seconds(3_599)))
        #expect(startupCheck)
        #expect(!earlyRetry)
        #expect(!manualCheck)
        #expect(schedule.nextCheck == firstInterval)

        let scheduledCheck = schedule.advanceIfDue(at: firstInterval)
        #expect(scheduledCheck)
        #expect(schedule.nextCheck == start.advanced(by: .seconds(7_200)))
    }

    @Test
    func catchesUpOnceAfterWakeWithoutMovingTheHourlyCadence() {
        let start = ContinuousClock.now
        let wake = start.advanced(by: .seconds(10_810))
        var schedule = AntigravityUsageSchedule(startingAt: start)

        let catchUpCheck = schedule.advanceIfDue(at: wake)
        let duplicateCheck = schedule.advanceIfDue(at: wake)
        #expect(catchUpCheck)
        #expect(!duplicateCheck)
        #expect(schedule.hasPendingHourlyCheck)
        #expect(schedule.nextCheck == start.advanced(by: .seconds(14_400)))
    }

    @Test
    func defersABusyHourlyCheckWithoutChangingTheNextHour() {
        let start = ContinuousClock.now
        let completed = start.advanced(by: .seconds(60))
        var schedule = AntigravityUsageSchedule(startingAt: start)

        _ = schedule.advanceIfDue(at: start)
        #expect(schedule.nextWake(after: start) == start.advanced(by: .seconds(300)))
        #expect(schedule.hasPendingHourlyCheck)
        #expect(schedule.nextWake(after: start.advanced(by: .seconds(3_595))) == schedule.nextCheck)

        schedule.completePendingCheck()
        #expect(!schedule.hasPendingHourlyCheck)
        #expect(schedule.nextWake(after: completed) == start.advanced(by: .seconds(3_600)))
    }

    @Test
    func aManualReadingCanServeThePendingHourWithoutAddingAnotherCheck() {
        let start = ContinuousClock.now
        let later = start.advanced(by: .seconds(50))
        var schedule = AntigravityUsageSchedule(startingAt: start)

        _ = schedule.advanceIfDue(at: start)
        schedule.completePendingCheck()
        let duplicateCheck = schedule.advanceIfDue(at: later)

        #expect(!duplicateCheck)
        #expect(!schedule.hasPendingHourlyCheck)
        #expect(schedule.nextWake(after: later) == start.advanced(by: .seconds(3_600)))
    }

    @Test
    func keepsPendingHourlySlotAndRetriesInFiveMinutesWhenInterrupted() {
        let start = ContinuousClock.now
        let retryAt = start.advanced(by: .seconds(300))
        var schedule = AntigravityUsageSchedule(startingAt: start)

        let due = schedule.advanceIfDue(at: start)
        #expect(due)
        #expect(schedule.hasPendingHourlyCheck)
        #expect(schedule.nextCheck == start.advanced(by: .seconds(3_600)))

        // When checkAntigravityUsage returns false (e.g. a manual check failed),
        // completePendingCheck() is not called, so the slot retries after five minutes.
        let duplicateDue = schedule.advanceIfDue(at: retryAt)
        #expect(!duplicateDue)
        #expect(schedule.hasPendingHourlyCheck)
        #expect(schedule.nextWake(after: retryAt) == retryAt.advanced(by: .seconds(300)))
        #expect(schedule.nextCheck == start.advanced(by: .seconds(3_600)))
    }
}
