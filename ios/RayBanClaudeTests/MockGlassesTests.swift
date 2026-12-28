import MWDATCore
import MWDATMockDevice
import XCTest
@testable import RayBanClaude

/// The camera path against Meta's simulated glasses (MWDATMockDevice).
@MainActor
final class MockGlassesTests: XCTestCase {
    private func fixture(_ name: String, _ type: String) throws -> URL {
        try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: type))
    }

    override func tearDown() async throws {
        await MockDeviceKit.shared.disable()
        try await super.tearDown()
    }

    func testPhotoArrivesFromTheGlasses() async throws {
        try? Wearables.configure()
        WearablesSupport.isConfigured = true
        MockDeviceKit.shared.enable()
        let glasses = try MockDeviceKit.shared.pairGlasses(model: .rayBanMeta)
        glasses.powerOn()
        glasses.unfold()
        glasses.don()
        glasses.services.camera.setCameraFeed(fileURL: try fixture("camera-feed", "mp4"))
        glasses.services.camera.setCapturedImage(fileURL: try fixture("photo", "jpg"))

        let manager = RayBanManager()
        manager.startMonitoringRegistration()
        try manager.start()
        let photo = await manager.capturePhoto()
        let image = UIImage(data: try XCTUnwrap(photo, "no photo – status: \(manager.connectionStatus)"))
        XCTAssertGreaterThan(try XCTUnwrap(image).size.width, 100)
        manager.stop()
    }
}
