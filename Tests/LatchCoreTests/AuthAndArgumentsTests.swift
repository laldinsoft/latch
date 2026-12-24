import XCTest
@testable import LatchCore

final class AuthAndArgumentsTests: XCTestCase {
    func testOnlyAPlainSuccessIsASuccess() {
        XCTAssertEqual(AuthOutcome.from(success: true, errorCode: nil), .success)
        // A reply that says success but carries an error is not trusted.
        XCTAssertEqual(AuthOutcome.from(success: true, errorCode: LAErrorCode.appCancel), .cancelled)
        XCTAssertEqual(AuthOutcome.from(success: true, errorCode: -99), .unavailable(-99))
        XCTAssertEqual(AuthOutcome.from(success: false, errorCode: nil), .unavailable(0))
    }

    func testErrorCodes() {
        XCTAssertEqual(AuthOutcome.from(success: false, errorCode: LAErrorCode.userCancel), .cancelled)
        XCTAssertEqual(AuthOutcome.from(success: false, errorCode: LAErrorCode.systemCancel), .cancelled)
        XCTAssertEqual(AuthOutcome.from(success: false, errorCode: LAErrorCode.appCancel), .cancelled, "Latch's own invalidate()")
        XCTAssertEqual(AuthOutcome.from(success: false, errorCode: LAErrorCode.userFallback), .cancelled)
        XCTAssertEqual(AuthOutcome.from(success: false, errorCode: LAErrorCode.authenticationFailed), .failed)
        XCTAssertEqual(AuthOutcome.from(success: false, errorCode: LAErrorCode.biometryLockout), .failed)
        for code in [LAErrorCode.passcodeNotSet, LAErrorCode.biometryNotAvailable, LAErrorCode.biometryNotEnrolled,
                     LAErrorCode.invalidContext, LAErrorCode.notInteractive] {
            XCTAssertEqual(AuthOutcome.from(success: false, errorCode: code), .unavailable(code))
        }
    }

    func testPromptProcesses() {
        for yes in ["/System/Library/Frameworks/LocalAuthentication.framework/Support/coreautha.bundle/Contents/MacOS/coreautha",
                    "/System/Library/Frameworks/Security.framework/Versions/A/MachServices/SecurityAgent.bundle/Contents/MacOS/SecurityAgent",
                    "/System/Library/PrivateFrameworks/LocalAuthenticationUI.framework/Versions/A/XPCServices/Some.xpc/Contents/MacOS/Some",
                    "/System/Library/CoreServices/LocalAuthenticationRemoteService.app/Contents/MacOS/LocalAuthenticationRemoteService"] {
            XCTAssertTrue(PromptProcess.isAuthenticationUI(executablePath: yes), yes)
        }
        for no in ["/Applications/coreautha.app/Contents/MacOS/coreautha",           // the right name, the wrong place
                   "/Users/someone/Library/LocalAuthentication.framework/x",
                   "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock",
                   "/System/Library/CoreServices/ControlCenter.app/Contents/MacOS/ControlCenter",
                   "/System/Library/CoreServices/SystemUIServer.app/Contents/MacOS/SystemUIServer",
                   "/System/Library/../../Applications/coreautha",
                   "/Applications/Safari.app/Contents/MacOS/Safari", ""] {
            XCTAssertFalse(PromptProcess.isAuthenticationUI(executablePath: no), no)
        }
    }

    func testOnlyDialogSizedWindowsCountAsThePrompt() {
        let screens = [CGRect(x: 0, y: 0, width: 1512, height: 982), CGRect(x: 1512, y: 0, width: 2560, height: 1440)]
        XCTAssertTrue(PromptProcess.isPlausibleWindow(CGRect(x: 556, y: 300, width: 400, height: 260), screens: screens))
        XCTAssertFalse(PromptProcess.isPlausibleWindow(screens[0], screens: screens), "a full-screen layer")
        XCTAssertFalse(PromptProcess.isPlausibleWindow(CGRect(x: 0, y: 0, width: 1200, height: 700), screens: screens),
                       "over half the smaller screen")
        XCTAssertFalse(PromptProcess.isPlausibleWindow(CGRect(x: 10, y: 10, width: 20, height: 20), screens: screens))
    }

    func testShortcutText() {
        XCTAssertEqual(Shortcut.standard.symbols, "⌃⌥L")
        XCTAssertEqual(Shortcut.standard.spoken, "Control–Option–L")
        XCTAssertEqual(Shortcut.standard.keyCode, 37, "kVK_ANSI_L")
    }

    #if DEBUG
    func testLockForArgument() {
        XCTAssertEqual(DebugLockArgument.parse(["Latch"]), .absent)
        XCTAssertEqual(DebugLockArgument.parse(["Latch", "--lock-for", "30"]), .seconds(30))
        XCTAssertEqual(DebugLockArgument.parse(["Latch", "--lock-for", "12.5"]), .seconds(12.5))
        for bad in [["Latch", "--lock-for"], ["Latch", "--lock-for", "x"], ["Latch", "--lock-for", "0"],
                    ["Latch", "--lock-for", "-5"], ["Latch", "--lock-for", "601"], ["Latch", "--lock-for", "inf"],
                    ["Latch", "--lock-for", "nan"]] {
            guard case .invalid = DebugLockArgument.parse(bad) else { return XCTFail("\(bad)") }
        }
    }
    #endif
}
