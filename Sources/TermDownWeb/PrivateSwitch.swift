import Foundation

/// Sets a private WebKit switch that takes one `BOOL`, when the object answers to it. Returns whether it did.
///
/// The method is called through its implementation with a real `BOOL`: `perform(_:with:)` would pass an object
/// pointer, which the method reads as true whatever value was meant.
@MainActor
enum PrivateSwitch {
  typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void

  static func set(_ object: NSObject, _ name: String, to value: Bool) -> Bool {
    let selector = NSSelectorFromString(name)
    guard object.responds(to: selector) else { return false }
    let setter = unsafeBitCast(object.method(for: selector), to: Setter.self)
    setter(object, selector, value)
    return true
  }
}
