@testable import IMV2ServerApp
import Testing

@Suite("Coverage authorization frontdoor composition")
struct GatewayFrontdoorAssemblyTests {
    @Test("coverage fits the single batcher and always leaves a slot for ordinary reads",
        arguments: [(384, 4), (4, 3), (1, 0), (0, 0)])
    func coverageQueueReservation(input: (Int, Int)) {
        #expect(GatewayFrontdoorAssembly.coverageReservedQueued(maximumReadQueued: input.0) == input.1)
    }
}
