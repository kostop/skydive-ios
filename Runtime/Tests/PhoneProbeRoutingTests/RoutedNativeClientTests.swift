import DeviceHubCore
import DeviceHubTransport
import Foundation
import PhoneProbeCore
import Testing
@testable import PhoneProbeRouting

private func fixture() throws -> NativeRemoteSessionRequest {
    try NativeRemoteSessionRequest(generation: SessionGeneration(rawValue: UUID()),
        controller: NativeControllerIdentity(identifier: UUID(), udid: "synthetic-controller",
            longTermSecretKey: Data(repeating: 1, count: 32), alternateIRK: Data(repeating: 2, count: 16)),
        target: NativeTargetPairingRecord(deviceID: DeviceID(rawValue: "synthetic-device"),
            accountIdentifier: "synthetic-account", peerIdentifier: "synthetic-peer",
            peerPublicKey: Data(repeating: 3, count: 32), peerAlternateIRK: Data(repeating: 4, count: 16),
            displayName: "Fixture", productType: "FixturePhone", completion: .committed),
        service: NativeRemoteService(endpoint: NativeResolvedEndpoint(family: .ipv6,
            address: Data([0xfe, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2]),
            scopeID: 8, port: 54321), identifier: UUID(), authTags: [Data([1, 2, 3, 4, 5, 6])]))
}

private actor Calls {
    var requests: [NativeRemoteSessionRequest] = []
    func add(_ value: NativeRemoteSessionRequest) { requests.append(value) }
}

private func stub(_ calls: Calls, failure: NativeSessionFailure? = nil) -> NativeSessionClient {
    NativeSessionClient(capabilities: .requiredLiveControl,
        makePairingSession: { (_) async throws(NativeSessionFailure) in inertSession() },
        makeRemoteSession: { (request) async throws(NativeSessionFailure) in
            await calls.add(request)
            return inertSession()
        },
        verifyRemotePairing: { (request) async throws(NativeSessionFailure) in
            await calls.add(request)
            if let failure { throw failure }
        })
}

private func inertSession() -> NativeSession {
    NativeSession(events: AsyncThrowingStream { $0.finish() },
        start: {}, completePersistence: { _, _ in }, send: { _ in }, cancel: {})
}

@Test func routingChangesOnlyDestinationAndPreservesAuthenticatedIdentity() throws {
    let original = try fixture()
    let route = try ConnectionRoute(mode: .localVPN, peer: "10.7.0.1/32")
    let routed = try RoutedNativeClient.request(original, route: route, interfaceIndex: 7)
    #expect(routed.service.endpoint.address == Data([10, 7, 0, 1]))
    #expect(routed.service.endpoint.family == .ipv4)
    #expect(routed.service.endpoint.scopeID == 7)
    #expect(routed.service.endpoint.port == 49152)
    #expect(routed.service.identifier == original.service.identifier)
    #expect(routed.service.authTags == original.service.authTags)
    #expect(routed.generation == original.generation)
    #expect(routed.controller.identifier == original.controller.identifier)
    #expect(routed.controller.longTermSecretKey == original.controller.longTermSecretKey)
    #expect(routed.controller.alternateIRK == original.controller.alternateIRK)
    #expect(routed.controller.udid == original.controller.udid)
    #expect(routed.target.peerPublicKey == original.target.peerPublicKey)
    #expect(routed.target.peerAlternateIRK == original.target.peerAlternateIRK)
    #expect(routed.target.peerIdentifier == original.target.peerIdentifier)
    #expect(routed.target.deviceID == original.target.deviceID)
    #expect(routed.target.completion == original.target.completion)
    let direct = try RoutedNativeClient.request(original, route: ConnectionRoute(mode: .direct, peer: ""), interfaceIndex: 0)
    #expect(direct.service.endpoint == original.service.endpoint)
    let advertised = try RoutedNativeClient.request(original,
        route: ConnectionRoute(mode: .vpnAdvertisedPort, peer: "10.7.0.1"), interfaceIndex: 7)
    #expect(advertised.service.endpoint.port == original.service.endpoint.port)
}

@Test func discoveryAndSessionUseTheSameVPNRoute() async throws {
    let calls = Calls()
    let diagnostics = RouteDiagnostics(mode: .localVPN)
    let client = RoutedNativeClient.wrap(stub(calls),
        route: try ConnectionRoute(mode: .localVPN, peer: "10.7.0.1"), diagnostics: diagnostics, check: { _ in .init(.tunnel, index: 7) })
    let request = try fixture()
    try await client.verifyRemotePairing(request)
    let session = try await client.makeRemoteSession(request)
    try await session.cancel()
    let captured = await calls.requests
    #expect(captured.count == 2)
    #expect(captured.allSatisfy { $0.service.endpoint.scopeID == 7 })
    #expect(captured.allSatisfy { $0.service.endpoint.address == Data([10, 7, 0, 1]) && $0.service.endpoint.port == 49152 })
    let snapshot = await diagnostics.snapshot()
    #expect(snapshot.verificationSuccesses == 1)
    #expect(snapshot.verificationAttempts == 1)
}

@Test func cellularDefaultCanOnlyUseOneVerifiedScopedVPNRoute() {
    let interfaces: [VPNRouteCheck.Interface] = [
        .init(name: "pdp_ip0", index: 1, address: 100),
        .init(name: "utun3", index: 7, address: 200),
        .init(name: "utun4", index: 8, address: 300),
        .init(name: "en0", index: 9, address: 400),
    ]
    func resolve(_ paths: [UInt32: UInt32], local: Bool = true) -> VPNRouteCheck.Selection {
        VPNRouteCheck.select(interfaces, localVPN: local) { paths[$0] }
    }
    #expect(resolve([0: 100, 7: 200]) == .init(.tunnel, index: 7))
    #expect(resolve([0: 100, 7: 100]).status == .otherInterface)
    #expect(resolve([0: 100, 7: 200, 8: 300]).status == .otherInterface)
    #expect(resolve([0: 100, 7: 200], local: false).status == .otherInterface)
    #expect(resolve([0: 400, 7: 200]).status == .otherInterface)
    #expect(resolve([0: 300, 7: 200, 8: 300]) == .init(.tunnel, index: 8))
    #expect(resolve([:]).status == .unavailable)
}

@Test(arguments: [VPNRouteStatus.localAddress, .otherInterface, .unavailable, .tunnel, .direct])
func missingVPNNeverCallsNativeTransport(_ status: VPNRouteStatus) async throws {
    let calls = Calls()
    let diagnostics = RouteDiagnostics(mode: .localVPN)
    let client = RoutedNativeClient.wrap(stub(calls),
        route: try ConnectionRoute(mode: .localVPN, peer: "10.7.0.1"), diagnostics: diagnostics, check: { _ in .init(status) })
    let request = try fixture()
    await #expect(throws: NativeSessionFailure.self) { try await client.verifyRemotePairing(request) }
    await #expect(throws: NativeSessionFailure.self) { try await client.makeRemoteSession(request) }
    #expect(await calls.requests.isEmpty)
    #expect(await diagnostics.snapshot().verificationSuccesses == 0)
}

@Test func authenticationFailureIsPreservedWithoutFallbackOrFalseSuccess() async throws {
    let calls = Calls()
    let diagnostics = RouteDiagnostics(mode: .localVPN)
    let failure = NativeSessionFailure(code: "pair_verify_failed", stage: "pair_verify_m2_signature", retryable: false)
    let client = RoutedNativeClient.wrap(stub(calls, failure: failure),
        route: try ConnectionRoute(mode: .localVPN, peer: "10.7.0.1"), diagnostics: diagnostics, check: { _ in .init(.tunnel, index: 7) })
    await #expect(throws: failure) { try await client.verifyRemotePairing(fixture()) }
    #expect(await calls.requests.count == 1)
    let snapshot = await diagnostics.snapshot()
    #expect(snapshot.verificationSuccesses == 0)
    #expect(snapshot.events.last?.stage == "pair_verify_m2_signature")
    let json = String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self)
    #expect(!json.contains("10.7.0.1"))
    #expect(!json.contains("synthetic-device"))
    #expect(!json.contains("synthetic-peer"))
}

@Test func directLoopbackEndpointOnlyAppliesToLocalVPNMode() throws {
    let vpnRoute = try ConnectionRoute(mode: .localVPN, peer: "10.7.0.1/32")
    let endpoint = try #require(try RoutedNativeClient.directLoopbackEndpoint(for: vpnRoute))
    #expect(endpoint.family == .ipv4)
    #expect(endpoint.address == Data([10, 7, 0, 1]))
    #expect(endpoint.scopeID == 0)
    #expect(endpoint.port == 49152)

    let directRoute = try ConnectionRoute(mode: .direct, peer: "")
    #expect(try RoutedNativeClient.directLoopbackEndpoint(for: directRoute) == nil)

    let advertisedRoute = try ConnectionRoute(mode: .vpnAdvertisedPort, peer: "10.7.0.1")
    #expect(try RoutedNativeClient.directLoopbackEndpoint(for: advertisedRoute) == nil)
}
