import AppKit
import AuthenticationServices
import Foundation
import Security

/// Sets your Teams status through Microsoft Graph, signed in to Microsoft
/// 365 with an app registration you give Shifty (it has none of its own).
/// Asks only for Presence.ReadWrite: your own status, nothing else. The
/// refresh token stays in your login keychain; the account it's for is
/// shown in Settings.
@MainActor
final class GraphPresence {
  static let shared = GraphPresence()

  /// The signed-in account's name and user id, for Settings and the
  /// presence calls. Not secret.
  nonisolated static let accountKey = "teams.graph.account"
  nonisolated static let userKey = "teams.graph.user"
  private static let keychainService = "com.jeffreylayton.shifty.microsoft365"

  enum Failure: LocalizedError {
    case noClientID, notSignedIn, cancelled
    case refused(String)

    var errorDescription: String? {
      switch self {
      case .noClientID: "Add your app's client ID first."
      case .notSignedIn: "Sign in to Microsoft 365 in Settings."
      case .cancelled: "Sign-in was cancelled."
      case .refused(let message): message
      }
    }
  }

  private var session: ASWebAuthenticationSession?
  /// The window the sign-in sheet hangs from, kept while it's up.
  private var anchor: Anchor?
  private var access: (token: String, expires: Date)?
  private let defaults = UserDefaults.standard

  var isSignedIn: Bool { defaults.string(forKey: Self.userKey) != nil }

  // MARK: Signing in

  /// Signs in in the browser, asking you to approve Presence.ReadWrite the
  /// first time. Your organization may have to approve the app instead.
  func signIn(clientID: String, tenant: String) async throws {
    let clientID = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clientID.isEmpty else { throw Failure.noClientID }
    let verifier = GraphAuth.codeVerifier()
    let state = UUID().uuidString
    let url = GraphAuth.authorizeURL(
      clientID: clientID, tenant: tenant, challenge: GraphAuth.challenge(for: verifier),
      state: state)

    let answer = try await browse(url)
    switch GraphAuth.callback(answer, state: state) {
    case .code(let code)?:
      let tokens = try await token(
        tenant: tenant,
        body: GraphAuth.codeBody(clientID: clientID, code: code, verifier: verifier))
      guard let id = tokens.id, let account = GraphAuth.account(idToken: id) else {
        throw Failure.refused("Microsoft didn't say who signed in.")
      }
      keep(tokens)
      defaults.set(account.user, forKey: Self.userKey)
      defaults.set(account.name, forKey: Self.accountKey)
    case .failed(let message)?:
      throw Failure.refused(message)
    case nil:
      throw Failure.cancelled
    }
  }

  func signOut() {
    access = nil
    session?.cancel()
    session = nil
    anchor = nil
    defaults.removeObject(forKey: Self.userKey)
    defaults.removeObject(forKey: Self.accountKey)
    keychain(nil)
  }

  private func browse(_ url: URL) async throws -> URL {
    session?.cancel()
    let anchor = Anchor(
      window: NSApp.keyWindow ?? NSApp.windows.first { $0.isVisible } ?? NSWindow())
    return try await withCheckedThrowingContinuation { continuation in
      let once = Once(continuation)
      let session = ASWebAuthenticationSession(
        url: url, callback: .customScheme(GraphAuth.scheme)
      ) { url, error in
        DispatchQueue.main.async {
          if let url {
            once.finish(.success(url))
          } else if let error = error as? ASWebAuthenticationSessionError,
            error.code == .canceledLogin
          {
            once.finish(.failure(Failure.cancelled))
          } else {
            once.finish(.failure(error ?? Failure.cancelled))
          }
        }
      }
      session.presentationContextProvider = anchor
      session.prefersEphemeralWebBrowserSession = false
      self.session = session
      self.anchor = anchor
      NSApp.activate()
      if !session.start() { once.finish(.failure(Failure.cancelled)) }
    }
  }

  // MARK: Presence

  /// Sets `status` as your preferred presence, for up to four hours.
  func set(_ status: TeamsBreakStatus, clientID: String, tenant: String) async throws {
    try await post(
      "setUserPreferredPresence", body: GraphAuth.setBody(status), clientID: clientID,
      tenant: tenant)
  }

  /// Clears your preferred presence, so Teams goes back to setting it
  /// itself.
  func clear(clientID: String, tenant: String) async throws {
    try await post(
      "clearUserPreferredPresence", body: Data("{}".utf8), clientID: clientID, tenant: tenant)
  }

  private func post(_ action: String, body: Data, clientID: String, tenant: String) async throws
  {
    guard let user = defaults.string(forKey: Self.userKey) else { throw Failure.notSignedIn }
    let token = try await accessToken(clientID: clientID, tenant: tenant)
    var request = URLRequest(url: GraphAuth.presenceURL(user: user, action: action))
    request.httpMethod = "POST"
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = body
    let (data, response) = try await URLSession.shared.data(for: request)
    let code = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard (200..<300).contains(code) else {
      if code == 401 { access = nil }
      throw Failure.refused(
        "Microsoft 365 said \(code)" + (GraphAuth.errorText(data).map { ": \($0)" } ?? "."))
    }
  }

  // MARK: Tokens

  private func accessToken(clientID: String, tenant: String) async throws -> String {
    if let access, access.expires > Date().addingTimeInterval(60) { return access.token }
    let clientID = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clientID.isEmpty else { throw Failure.noClientID }
    guard let refresh = keychain() else { throw Failure.notSignedIn }
    let tokens = try await token(
      tenant: tenant, body: GraphAuth.refreshBody(clientID: clientID, refresh: refresh))
    keep(tokens)
    return tokens.access
  }

  private func token(tenant: String, body: Data) async throws -> GraphAuth.Tokens {
    var request = URLRequest(url: GraphAuth.tokenURL(tenant: tenant))
    request.httpMethod = "POST"
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    request.httpBody = body
    let (data, response) = try await URLSession.shared.data(for: request)
    let code = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard code == 200, let tokens = GraphAuth.tokens(from: data) else {
      throw Failure.refused(
        "Microsoft sign-in said \(code)" + (GraphAuth.errorText(data).map { ": \($0)" } ?? "."))
    }
    return tokens
  }

  private func keep(_ tokens: GraphAuth.Tokens) {
    access = (tokens.access, Date().addingTimeInterval(tokens.expiresIn))
    if let refresh = tokens.refresh { keychain(refresh) }
  }

  // MARK: Keychain

  private var keychainQuery: [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: Self.keychainService,
      kSecAttrAccount as String: "refresh-token",
    ]
  }

  /// The saved refresh token.
  private func keychain() -> String? {
    var query = keychainQuery
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var item: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
      let data = item as? Data
    else { return nil }
    return String(data: data, encoding: .utf8)
  }

  /// Saves the refresh token, or deletes it for nil.
  private func keychain(_ value: String?) {
    SecItemDelete(keychainQuery as CFDictionary)
    guard let value else { return }
    var item = keychainQuery
    item[kSecValueData as String] = Data(value.utf8)
    item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    let status = SecItemAdd(item as CFDictionary, nil)
    if status != errSecSuccess { log("save Microsoft 365 sign-in:", status) }
  }
}

/// Where the sign-in sheet shows.
private final class Anchor: NSObject, ASWebAuthenticationPresentationContextProviding {
  let window: NSWindow

  init(window: NSWindow) { self.window = window }

  func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
    window
  }
}

/// Resumes the sign-in once, whichever answer comes first. Only used on the
/// main thread.
private final class Once: @unchecked Sendable {
  private var continuation: CheckedContinuation<URL, Error>?

  init(_ continuation: CheckedContinuation<URL, Error>) { self.continuation = continuation }

  func finish(_ result: Result<URL, Error>) {
    guard let continuation else { return }
    self.continuation = nil
    continuation.resume(with: result)
  }
}
