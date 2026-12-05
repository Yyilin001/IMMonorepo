import Testing
import IMCore

struct RoomCursorBoundsTests {
    @Test(arguments: [UInt64(0), 1, UInt64(Int64.max), UInt64(Int64.max) + 1, UInt64.max])
    func bounds(value: UInt64) throws {
        if value > UInt64(Int64.max) {
            #expect(throws: RevisionValidationError.outOfRange) { try RoomCursor(value) }
        } else {
            let cursor = try RoomCursor(value)
            #expect(cursor.rawValue == value)
            #expect(cursor.signedValue == Int64(exactly: value))
            #expect(Set([cursor, try RoomCursor(value)]).count == 1)
        }
    }
}
