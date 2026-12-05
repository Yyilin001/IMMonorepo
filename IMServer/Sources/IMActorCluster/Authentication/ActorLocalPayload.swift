import IMActorContracts

/// Exact local authority passes models; no wire encoder runs for budgeting.
struct ActorLocalPayload<Body: Sendable>: Sendable {
    let body: Body
    let byteCount: Int
    init(_ body: Body) throws {
        self.body = body
        self.byteCount = ActorPayloadBudget.retainedBytes(of: body)
    }
}
