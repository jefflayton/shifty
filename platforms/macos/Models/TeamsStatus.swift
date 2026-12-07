import CryptoKit
import Foundation

/// The Teams status Shifty sets while you're on a break.
enum TeamsBreakStatus: String, CaseIterable, Identifiable {
  case away, beRightBack, offline, busy, doNotDisturb

  var id: Self { self }

  var label: String {
    switch self {
    case .away: "Away"
    case .beRightBack: "Be Right Back"
    case .offline: "Appear Offline"
    case .busy: "Busy"
    case .doNotDisturb: "Do Not Disturb"
    }
  }

  /// Teams' own command for it, typed in its search box.
  var command: String {
    switch self {
    case .away: "/away"
    case .beRightBack: "/brb"
    case .offline: "/offline"
    case .busy: "/busy"
    case .doNotDisturb: "/dnd"
    }
  }

  /// Microsoft Graph's availability and activity for it, as
  /// setUserPreferredPresence takes them.
  var graph: (availability: String, activity: String) {
    switch self {
    case .away: ("Away", "Away")
    case .beRightBack: ("BeRightBack", "BeRightBack")
    case .offline: ("Offline", "OffWork")
    case .busy: ("Busy", "Busy")
    case .doNotDisturb: ("DoNotDisturb", "DoNotDisturb")
    }
  }

  /// Teams' command that puts you back once the break is over. Teams'
  /// /reset only works in a chat's message box, where a slip would send it,
  /// so the Teams app way ends on Available.
  static let backCommand = "/available"
}

/// How Shifty changes your Teams status.
enum TeamsStatusMethod: String, CaseIterable, Identifiable {
  /// Types Teams' own status command into its search box. Needs only
  /// Accessibility access, and brings Teams forward for a moment.
  case teamsApp
  /// Sets it through Microsoft Graph, signed in to Microsoft 365. Quiet,
  /// and puts the status back to automatic, but needs an app registration
  /// your organization allows.
  case microsoft365

  var id: Self { self }

  var label: String {
    switch self {
    case .teamsApp: "Teams App"
    case .microsoft365: "Microsoft 365 Sign-In"
    }
  }
}

/// When to set your Teams status and when to put it back: set once when a
/// break starts, back when it ends, you clock out, or the setting goes off.
/// What Shifty set is kept (see `TeamsStatusController`), so a relaunch in
/// the middle of a break still puts it back.
struct TeamsStatusFollower: Equatable {
  enum Step: Equatable {
    case set(TeamsBreakStatus, TeamsStatusMethod)
    /// Put back what the method set.
    case restore(TeamsStatusMethod)
  }

  /// The method that set your status, until it's put back; nil while
  /// Teams' status is yours.
  var applied: TeamsStatusMethod?
  /// Shifty already tried this break, so a failed try (Teams closed, say)
  /// isn't repeated every few seconds.
  var tried = false

  /// What to do now, if anything. A set counts as tried at once; call
  /// `didSet` when it worked. A restore clears `applied` at once, worked or
  /// not, so a failure doesn't keep bringing Teams forward.
  mutating func next(
    enabled: Bool, onBreak: Bool, status: TeamsBreakStatus, method: TeamsStatusMethod
  ) -> Step? {
    if enabled && onBreak {
      guard applied == nil, !tried else { return nil }
      tried = true
      return .set(status, method)
    }
    tried = false
    guard let applied else { return nil }
    self.applied = nil
    return .restore(applied)
  }

  mutating func didSet(_ method: TeamsStatusMethod) { applied = method }
}

extension ShiftModel {
  /// Whether you're on a break now, for your Teams status: one you started,
  /// or a planned one you're in, while clocked in.
  func isTakingBreak(now: Date = Date()) -> Bool {
    isClockedIn && (isOnBreak || isInPlannedBreak(now: now))
  }
}

/// Teams' search box, as Accessibility describes it. The Teams app way only
/// types, and presses Return, while this is what has focus, so a command
/// can't land in a chat.
enum TeamsSearchField {
  static let roles: Set<String> = ["AXTextField", "AXComboBox", "AXSearchField", "AXTextArea"]

  /// Whether an element with this role, subrole and texts (its title,
  /// description, placeholder, help) is a search box.
  static func matches(role: String?, subrole: String?, texts: [String?]) -> Bool {
    guard let role, roles.contains(role) else { return false }
    if subrole == "AXSearchField" || role == "AXSearchField" { return true }
    return texts.contains { $0?.localizedCaseInsensitiveContains("search") == true }
  }
}

/// Signing in to Microsoft 365 for Graph's presence API: OAuth's
/// authorization code flow with PKCE, as a public client, so there's no
/// secret to keep. Only builds and reads requests; `GraphPresence` sends
/// them.
enum GraphAuth {
  /// The redirect URI to register on the app: Mobile and desktop
  /// applications, shifty://auth.
  static let scheme = "shifty"
  static let redirect = "shifty://auth"
  static let scopes = "openid profile offline_access https://graph.microsoft.com/Presence.ReadWrite"
  static let defaultTenant = "organizations"
  /// How long a status set for a break lasts if Shifty can't put it back.
  static let expiration = "PT4H"

  struct Tokens: Equatable {
    var access: String
    var refresh: String?
    var expiresIn: TimeInterval
    var id: String?
  }

  /// The tenant to sign in to: yours by domain or id, or any work account.
  static func tenant(_ text: String) -> String {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty,
      trimmed.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "." })
    else { return defaultTenant }
    return trimmed
  }

  static func authorizeURL(clientID: String, tenant: String, challenge: String, state: String)
    -> URL
  {
    var parts = URLComponents(
      string: "https://login.microsoftonline.com/\(Self.tenant(tenant))/oauth2/v2.0/authorize")!
    parts.queryItems = [
      URLQueryItem(name: "client_id", value: clientID),
      URLQueryItem(name: "response_type", value: "code"),
      URLQueryItem(name: "redirect_uri", value: redirect),
      URLQueryItem(name: "response_mode", value: "query"),
      URLQueryItem(name: "scope", value: scopes),
      URLQueryItem(name: "state", value: state),
      URLQueryItem(name: "code_challenge", value: challenge),
      URLQueryItem(name: "code_challenge_method", value: "S256"),
      URLQueryItem(name: "prompt", value: "select_account"),
    ]
    return parts.url!
  }

  static func tokenURL(tenant: String) -> URL {
    URL(string: "https://login.microsoftonline.com/\(Self.tenant(tenant))/oauth2/v2.0/token")!
  }

  /// A fresh PKCE code verifier: 32 random bytes, base64url.
  static func codeVerifier() -> String {
    var bytes = [UInt8](repeating: 0, count: 32)
    for i in bytes.indices { bytes[i] = UInt8.random(in: .min ... .max) }
    return base64url(Data(bytes))
  }

  /// The S256 challenge for `verifier`.
  static func challenge(for verifier: String) -> String {
    base64url(Data(SHA256.hash(data: Data(verifier.utf8))))
  }

  static func base64url(_ data: Data) -> String {
    data.base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }

  enum Callback: Equatable {
    case code(String)
    /// Microsoft's error, like an admin having to approve the app.
    case failed(String)
  }

  /// What the sign-in came back with, or nil if it isn't ours (another
  /// state).
  static func callback(_ url: URL, state: String) -> Callback? {
    let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
    guard value("state") == state else { return nil }
    if let code = value("code"), !code.isEmpty { return .code(code) }
    let message = value("error_description") ?? value("error") ?? "Sign-in didn't finish."
    return .failed(message)
  }

  static func codeBody(clientID: String, code: String, verifier: String) -> Data {
    form([
      ("client_id", clientID), ("grant_type", "authorization_code"), ("code", code),
      ("redirect_uri", redirect), ("code_verifier", verifier), ("scope", scopes),
    ])
  }

  static func refreshBody(clientID: String, refresh: String) -> Data {
    form([
      ("client_id", clientID), ("grant_type", "refresh_token"), ("refresh_token", refresh),
      ("scope", scopes),
    ])
  }

  static func form(_ fields: [(String, String)]) -> Data {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._~")
    let body = fields.map { name, value in
      "\(name)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")"
    }
    return Data(body.joined(separator: "&").utf8)
  }

  /// The tokens in a token endpoint's answer.
  static func tokens(from data: Data) -> Tokens? {
    guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let access = json["access_token"] as? String
    else { return nil }
    let expires = (json["expires_in"] as? NSNumber)?.doubleValue
      ?? (json["expires_in"] as? String).flatMap { Double($0) } ?? 3600
    return Tokens(
      access: access, refresh: json["refresh_token"] as? String, expiresIn: expires,
      id: json["id_token"] as? String)
  }

  /// An error answer's message: Microsoft's description, else its code.
  static func errorText(_ data: Data) -> String? {
    guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return nil
    }
    if let error = json["error"] as? [String: Any] {
      return error["message"] as? String ?? error["code"] as? String
    }
    return json["error_description"] as? String ?? json["error"] as? String
  }

  /// A JWT's claims. Only for the id token's account and user id, which
  /// came straight from Microsoft over TLS; nothing here checks its
  /// signature.
  static func claims(_ jwt: String) -> [String: Any]? {
    let parts = jwt.split(separator: ".")
    guard parts.count >= 2 else { return nil }
    var payload = parts[1].replacingOccurrences(of: "-", with: "+")
      .replacingOccurrences(of: "_", with: "/")
    payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
    guard let data = Data(base64Encoded: payload) else { return nil }
    return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
  }

  /// The signed-in user's id and account name, from the id token.
  static func account(idToken: String) -> (user: String, name: String)? {
    guard let claims = claims(idToken), let user = claims["oid"] as? String else { return nil }
    let name = claims["preferred_username"] as? String ?? claims["name"] as? String ?? user
    return (user, name)
  }

  static func presenceURL(user: String, action: String) -> URL {
    let id = user.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? user
    return URL(string: "https://graph.microsoft.com/v1.0/users/\(id)/presence/\(action)")!
  }

  static func setBody(_ status: TeamsBreakStatus) -> Data {
    let (availability, activity) = status.graph
    let body = [
      "availability": availability, "activity": activity, "expirationDuration": expiration,
    ]
    return try! JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
  }
}
