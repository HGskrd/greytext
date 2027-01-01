import XCTest
@testable import Greytext

final class SettingsTests: XCTestCase {
    func testExclusionsPersistWithoutRestoringRemovedDefaults() throws {
        let name = "GreytextTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = Settings(defaults: defaults)
        XCTAssertEqual(settings.excluded, Set(Settings.defaultExcluded))
        settings.setExcluded("test.editor", excluded: true)
        XCTAssertTrue(Settings(defaults: defaults).isExcluded("test.editor"))
        settings.setExcluded("test.editor", excluded: false)
        XCTAssertFalse(Settings(defaults: defaults).isExcluded("test.editor"))
        XCTAssertTrue(settings.managedApps.contains("test.editor"))
        for id in settings.excluded { settings.setExcluded(id, excluded: false) }
        XCTAssertTrue(Settings(defaults: defaults).excluded.isEmpty)
    }
}
