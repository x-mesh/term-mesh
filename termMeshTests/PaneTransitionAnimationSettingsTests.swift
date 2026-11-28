import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

final class PaneTransitionAnimationSettingsTests: XCTestCase {
    func testCloseLandingRunsForQuietOrUnobservedOutput() {
        XCTAssertTrue(PaneTransitionAnimationSettings.shouldPlayCloseLanding(
            animationsEnabled: true, reduceMotion: false, outputQuietFor: nil
        ))
        XCTAssertTrue(PaneTransitionAnimationSettings.shouldPlayCloseLanding(
            animationsEnabled: true,
            reduceMotion: false,
            outputQuietFor: PaneTransitionAnimationSettings.closeLandingQuietThreshold
        ))
    }

    func testCloseLandingSkipsDuringRecentOutputOrDisabledMotion() {
        XCTAssertFalse(PaneTransitionAnimationSettings.shouldPlayCloseLanding(
            animationsEnabled: true,
            reduceMotion: false,
            outputQuietFor: PaneTransitionAnimationSettings.closeLandingQuietThreshold - 0.001
        ))
        XCTAssertFalse(PaneTransitionAnimationSettings.shouldPlayCloseLanding(
            animationsEnabled: false, reduceMotion: false, outputQuietFor: 1
        ))
        XCTAssertFalse(PaneTransitionAnimationSettings.shouldPlayCloseLanding(
            animationsEnabled: true, reduceMotion: true, outputQuietFor: 1
        ))
    }
}
