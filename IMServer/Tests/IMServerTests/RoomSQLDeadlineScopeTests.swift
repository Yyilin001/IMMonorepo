@testable import IMServerInfrastructure
import Testing

@Suite("Room SQL deadline scope reuse")
struct RoomSQLDeadlineScopeTests {
    @Test("nested scopes retain the earliest deadline and restore it after tightening")
    func nestedDeadlines() async {
        let outer = ContinuousClock.now + .seconds(10)
        let earlier = outer - .seconds(1)
        #expect(RoomSQLDeadline.current == nil)
        await RoomSQLDeadline.withDeadline(outer) {
            await RoomSQLDeadline.withDeadline(outer + .seconds(1)) {
                #expect(RoomSQLDeadline.current == outer)
            }
            await RoomSQLDeadline.withDeadline(outer) {
                #expect(RoomSQLDeadline.current == outer)
            }
            await RoomSQLDeadline.withDeadline(earlier) {
                #expect(RoomSQLDeadline.current == earlier)
            }
            #expect(RoomSQLDeadline.current == outer)
        }
        #expect(RoomSQLDeadline.current == nil)
    }

    @Test("selected batches replace inherited deadlines, including clearing the scope")
    func selectedDeadlineReplacesInherited() async {
        let inherited = ContinuousClock.now + .seconds(1)
        let selected = inherited + .seconds(1)
        await RoomSQLDeadline.withDeadline(inherited) {
            await RoomSQLDeadline.withSelectedDeadline(selected) {
                #expect(RoomSQLDeadline.current == selected)
            }
            await RoomSQLDeadline.withSelectedDeadline(nil) {
                #expect(RoomSQLDeadline.current == nil)
            }
            #expect(RoomSQLDeadline.current == inherited)
        }
    }

    @Test("throwing from a reused scope preserves task-local restoration")
    func throwingScopeRestoresDeadline() async {
        enum Failure: Error { case expected }
        let deadline = ContinuousClock.now + .seconds(1)
        do {
            try await RoomSQLDeadline.withDeadline(deadline) {
                try await RoomSQLDeadline.withDeadline(deadline) { throw Failure.expected }
            }
            Issue.record("expected failure")
        } catch {
            #expect(error is Failure)
        }
        #expect(RoomSQLDeadline.current == nil)
    }
}
