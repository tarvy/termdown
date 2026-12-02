import Foundation

public enum PointerShape: String, Sendable {
  case `default`
  case pointer
  case text
}

public enum TerminalSequences {
  public static func pointerShape(_ shape: PointerShape) -> String { "\u{1b}]22;\(shape.rawValue)\u{1b}\\" }

  public static let enableColorSchemeReports = "\u{1b}[?2031h"
  public static let enableInBandResizeReports = "\u{1b}[?2048h"
  public static let queryInBandResizeReports = "\u{1b}[?2048$p"
  public static let enableMouseMotion = "\u{1b}[?1003h"
  public static let enableKeyboardDisambiguation = "\u{1b}[>1u"
  public static let enableShiftCapture = "\u{1b}[>1s"
  public static let enableBracketedPaste = "\u{1b}[?2004h"

  public static let enableViewerModes =
    enableInBandResizeReports + enableMouseMotion + enableShiftCapture + enableKeyboardDisambiguation
    + enableColorSchemeReports + enableBracketedPaste

  public static let enter =
    "\u{1b}[?1049h\u{1b}[?25l\u{1b}[?1000h\u{1b}[?1006h\u{1b}[?1016h"

  public static let queryCellSize = "\u{1b}[16t"

  public static let restoreModes =
    "\u{1b}[?2004l\u{1b}[?2031l\u{1b}[<u\u{1b}[>0s\u{1b}[?1003l\u{1b}[?2048l\u{1b}[?1016l\u{1b}[?1006l\u{1b}[?1000l\u{1b}[?25h"
    + pointerShape(.default) + Kitty.deleteAll()

  public static let restoreScreen = "\u{1b}[?1049l"

  public static let restore = restoreModes + restoreScreen
}

/// A state in the Program Status Protocol (OSC 7501), which Rex shows as a tab's activity dot and message.
public enum ProgramState: String, Sendable {
  case idle
  case blocked
  case error
  /// Removes what termdown reported.
  case clear
}

extension TerminalSequences {
  /// The longest message termdown reports, in characters.
  public static let programStatusMessageLimit = 180

  /// `ESC ] 7501 ; state=S[:kind=question]:app=termdown:id=termdown[:msg=BASE64] ESC \`. The message loses its control
  /// characters (the protocol refuses a report whose message holds one) and is cut to `programStatusMessageLimit`
  /// characters. Every report, `clear` among them, names termdown's own record by `id`, so it never touches the root
  /// record that other programs in the pane report on. `blocked` is always a question for the person; `clear` carries
  /// no message.
  public static func programStatus(_ state: ProgramState, message: String = "", app: String = "termdown") -> String {
    var body = "state=\(state.rawValue)"
    if state == .blocked { body += ":kind=question" }
    body += ":app=\(app):id=\(app)"
    let text = String(
      String.UnicodeScalarView(message.unicodeScalars.filter { $0.properties.generalCategory != .control })
    )
    .trimmingCharacters(in: .whitespaces)
    if state != .clear, !text.isEmpty {
      body += ":msg=" + Data(String(text.prefix(programStatusMessageLimit)).utf8).base64EncodedString()
    }
    return "\u{1b}]7501;\(body)\u{1b}\\"
  }
}
