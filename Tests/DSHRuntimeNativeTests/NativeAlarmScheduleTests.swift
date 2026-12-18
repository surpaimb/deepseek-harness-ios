import DSHRuntime
import XCTest

final class NativeAlarmScheduleTests: XCTestCase {
    func testWeeklyScheduleCanonicalizesValidDays() throws {
        let schedule = try NativeWeeklyAlarmSchedule(hour: 0, minute: 59, weekdays: [.sunday, .tuesday, .monday])
        XCTAssertEqual(schedule.hour, 0)
        XCTAssertEqual(schedule.minute, 59)
        XCTAssertEqual(schedule.weekdays, [.monday, .tuesday, .sunday])
    }

    func testWeeklyScheduleRejectsInvalidTimeAndDays() {
        let inputs: [(Int, Int, [NativeAlarmWeekday])] = [
            (-1, 0, [.friday]), (24, 0, [.friday]), (9, -1, [.friday]), (9, 60, [.friday]),
            (9, 30, []), (9, 30, [.friday, .friday]),
        ]
        for (hour, minute, weekdays) in inputs {
            XCTAssertThrowsError(try NativeWeeklyAlarmSchedule(hour: hour, minute: minute, weekdays: weekdays)) { error in
                XCTAssertEqual(error as? NativeCapabilityError, .invalidAlarmSchedule)
            }
        }
    }
}
