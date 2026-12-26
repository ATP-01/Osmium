import Darwin
import Foundation
import ObjectiveC

/// Best-effort SpringBoard restart via FrontBoard's private
/// FBSSystemService. The client route every respring tool uses
/// (sbreload, Cephei's HBRespringController) is an
/// SBSRelaunchAction sent through
/// `-[FBSSystemService sendActions:withResult:]`; there is no
/// `exitAndRelaunch:` on the client service. There is no public
/// API and no entitlement guarantee on a certificate install: if
/// the private classes/selectors are missing, or the process is
/// still alive a moment after the call (FrontBoard ignored it),
/// the caller gets an honest failure instead of a fake success.
enum SpringBoardRespring {
    enum Failure: Error {
        /// Private framework/class/selector not present or not
        /// loadable from this process.
        case unavailable
        /// The action was sent but SpringBoard (and this process)
        /// kept running: FrontBoard refused/ignored it, most
        /// likely for lack of entitlement.
        case ignored
    }

    @MainActor
    static func restart() async throws {
        // The classes live in private frameworks that may not be
        // loaded into this process yet; a failed dlopen just
        // falls through to the NSClassFromString checks below.
        for framework in [
            "FrontBoardServices", "SpringBoardServices"
        ] {
            _ = dlopen(
                "/System/Library/PrivateFrameworks/\(framework)"
                    + ".framework/\(framework)",
                RTLD_LAZY)
        }
        guard let serviceClass = NSClassFromString("FBSSystemService"),
              let actionClass = NSClassFromString("SBSRelaunchAction")
        else { throw Failure.unavailable }

        typealias SharedService = @convention(c) (
            AnyClass, Selector
        ) -> Unmanaged<AnyObject>?
        // +[SBSRelaunchAction actionWithReason:options:targetURL:]
        // options is an NSUInteger bitmask; 0 = no fade transition.
        // The reason string is what asks for the render-server
        // restart; passing an unverified option bit could request
        // something stronger than a respring, so none is set.
        typealias MakeAction = @convention(c) (
            AnyClass, Selector, NSString, UInt, NSURL?
        ) -> Unmanaged<AnyObject>?
        // -[FBSSystemService sendActions:withResult:] — the result
        // block is optional; nil avoids guessing its signature.
        // Refusal is detected honestly by still being alive below.
        typealias SendActions = @convention(c) (
            AnyObject, Selector, NSSet, UnsafeRawPointer?
        ) -> Void

        let sharedSelector = Selector(("sharedService"))
        let makeSelector = Selector(
            ("actionWithReason:options:targetURL:"))
        let sendSelector = Selector(("sendActions:withResult:"))
        guard let sharedIMP = class_getClassMethod(
                serviceClass, sharedSelector),
              let makeIMP = class_getClassMethod(
                actionClass, makeSelector)
        else { throw Failure.unavailable }
        let shared = unsafeBitCast(
            method_getImplementation(sharedIMP), to: SharedService.self)
        let makeAction = unsafeBitCast(
            method_getImplementation(makeIMP), to: MakeAction.self)
        guard let service = shared(serviceClass, sharedSelector)?
                .takeUnretainedValue() as? NSObject,
              let action = makeAction(
                actionClass, makeSelector,
                "RestartRenderServer", 0, nil)?
                .takeUnretainedValue() as? NSObject,
              service.responds(to: sendSelector),
              let sendIMP = class_getInstanceMethod(
                type(of: service), sendSelector)
        else { throw Failure.unavailable }
        let sendActions = unsafeBitCast(
            method_getImplementation(sendIMP), to: SendActions.self)
        // NSSet(object:) retains the action for the send; the
        // locals keep service/action alive across the call.
        sendActions(
            service, sendSelector, NSSet(object: action), nil)
        // A real respring kills this process with SpringBoard. If
        // we are still running after a generous window, the
        // request was ignored (missing entitlement) — say so.
        // (2 s was too tight: a slow respring read as failure
        // moments before the process died anyway.)
        try await Task.sleep(for: .seconds(5))
        throw Failure.ignored
    }
}
