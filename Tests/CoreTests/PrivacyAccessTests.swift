import Foundation
import Testing

@testable import ShlCommander

@Suite("Privacy-protected folders")
struct PrivacyAccessTests {
    @Test("EPERM wrapped in a Cocoa error is a privacy denial")
    func wrappedEPERM() {
        let posix = NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
        let cocoa = NSError(
            domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError,
            userInfo: [NSUnderlyingErrorKey: posix])
        #expect(PrivacyAccess.isPrivacyDenial(cocoa))
    }

    @Test("EACCES is an ordinary permission problem")
    func plainEACCES() {
        let posix = NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
        let cocoa = NSError(
            domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError,
            userInfo: [NSUnderlyingErrorKey: posix])
        #expect(!PrivacyAccess.isPrivacyDenial(cocoa))
    }
}
