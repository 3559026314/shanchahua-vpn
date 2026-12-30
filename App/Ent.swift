#if !NOINJECT
import Foundation

/// 读自己进程签名里的 entitlements（判断证书/签名工具有没有把权限剥掉）
enum Ent {

    @_silgen_name("SecTaskCreateFromSelf")
    private static func SecTaskCreateFromSelf(_ allocator: CFAllocator?) -> CFTypeRef?

    @_silgen_name("SecTaskCopyValueForEntitlement")
    private static func SecTaskCopyValueForEntitlement(_ task: CFTypeRef?,
                                                      _ key: CFString,
                                                      _ error: UnsafeMutablePointer<Unmanaged<CFError>?>?) -> CFTypeRef?

    static func has(_ key: String) -> Bool {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        return SecTaskCopyValueForEntitlement(task, key as CFString, nil) != nil
    }

    static var siri: Bool { has("com.apple.developer.siri") }
    static var appGroup: Bool { has("com.apple.security.application-groups") }
    static var platform: Bool { has("platform-application") }
    static var networkExtension: Bool { has("com.apple.developer.networking.networkextension") }
}
#endif
