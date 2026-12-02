import Foundation

/// What a review pass says about the draft as a whole, besides its marks. A pass may have none: then it is a plain pass,
/// written exactly as before verdicts existed.
public enum PassVerdict: String, Sendable, Equatable, Codable, CaseIterable {
  case approve
  case approveWithNotes = "approve_with_notes"
  case requestChanges = "request_changes"

  /// How the verdict reads in a sentence: "Verdict: changes requested."
  public var label: String {
    switch self {
    case .approve: "approved"
    case .approveWithNotes: "approved with notes"
    case .requestChanges: "changes requested"
    }
  }

  /// The verdict that goes out. An approval that carries notes says so, so notes never travel under a bare approval,
  /// and an approval "with notes" that has none is a plain approval.
  public func resolved(hasNotes: Bool) -> PassVerdict {
    switch self {
    case .approve where hasNotes: .approveWithNotes
    case .approveWithNotes where !hasNotes: .approve
    default: self
    }
  }
}
