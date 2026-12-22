//===----------------------------------------------------------------------===//
// Copyright © 2025-2026 Apple Inc. and the Containerization project authors.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//   https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//===----------------------------------------------------------------------===//

import AsyncHTTPClient
import ContainerizationError
import ContainerizationExtras
import Foundation
import NIOHTTP1

struct TokenRequest {
    public static let authenticateHeaderName = "WWW-Authenticate"

    /// The realm against which the token should be requested.
    let realm: String
    /// The name of the service which hosts the resource. Optional, as registries are not
    /// required to supply a `service` parameter in their authentication challenge.
    let service: String?
    /// Whether to return a refresh token along with the bearer token.
    let offlineToken: Bool
    /// String identifying the client.
    let clientId: String
    /// The resource in question, formatted as one of the space-delimited entries from the scope parameters from the WWW-Authenticate header shown above.
    let scope: String?

    init(
        realm: String,
        service: String?,
        clientId: String,
        scope: String?,
        offlineToken: Bool = false
    ) {
        self.realm = realm
        self.service = service
        self.offlineToken = offlineToken
        self.clientId = clientId
        self.scope = scope
    }
}

struct TokenResponse: Codable, Hashable {
    /// An opaque Bearer token that clients should supply to subsequent requests in the Authorization header.
    let token: String?
    /// For compatibility with OAuth 2.0, we will also accept token under the name access_token.
    /// At least one of these fields must be specified, but both may also appear (for compatibility with older clients).
    /// When both are specified, they should be equivalent; if they differ the client's choice is undefined.
    let accessToken: String?
    ///  The duration in seconds since the token was issued that it will remain valid.
    ///  When omitted by the server, this defaults to 60 seconds.
    let expiresIn: UInt
    /// The UTC standard time at which a given token was issued.
    /// If issued_at is omitted by the server, the expiration is measured from when the token
    /// exchange completed, i.e. now.
    let issuedAt: Date
    /// Token which can be used to get additional access tokens for the same subject with different scopes.
    /// This token should be kept secure by the client and only sent to the authorization server which issues bearer tokens.
    /// This field will only be set when `offline_token=true` is provided in the request.
    let refreshToken: String?

    /// The scope this token was requested for, populated by `fetchToken` after decoding since it
    /// is not part of the server's response body.
    var scope: String?

    private enum CodingKeys: String, CodingKey {
        case token = "token"
        case accessToken = "access_token"
        case expiresIn = "expires_in"
        case issuedAt = "issued_at"
        case refreshToken = "refresh_token"
    }

    private static var isoFormatter: ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        token = try container.decodeIfPresent(String.self, forKey: .token)
        accessToken = try container.decodeIfPresent(String.self, forKey: .accessToken)
        refreshToken = try container.decodeIfPresent(String.self, forKey: .refreshToken)
        // Per spec, an omitted expires_in defaults to 60 seconds.
        expiresIn = try container.decodeIfPresent(UInt.self, forKey: .expiresIn) ?? 60
        // Per spec, an omitted issued_at means the expiration is measured from when the token
        // exchange completed, i.e. now.
        if let issuedAtString = try container.decodeIfPresent(String.self, forKey: .issuedAt),
            let issuedAt = Self.isoFormatter.date(from: issuedAtString)
        {
            self.issuedAt = issuedAt
        } else {
            self.issuedAt = Date()
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(token, forKey: .token)
        try container.encodeIfPresent(accessToken, forKey: .accessToken)
        try container.encodeIfPresent(refreshToken, forKey: .refreshToken)
        try container.encode(expiresIn, forKey: .expiresIn)
        try container.encode(Self.isoFormatter.string(from: issuedAt), forKey: .issuedAt)
    }

    func getToken() -> String? {
        if let t = token ?? accessToken {
            return "Bearer \(t)"
        }
        return nil
    }

    func isValid(scope: String?) -> Bool {
        let elapsed = Date().timeIntervalSince(issuedAt)
        guard elapsed < Double(expiresIn) else {
            return false
        }
        if let requiredScope = scope {
            return requiredScope == self.scope
        }
        return true
    }
}

struct AuthenticateChallenge: Equatable {
    let type: String
    let realm: String?
    let service: String?
    let scope: String?
    let error: String?

    init(type: String, realm: String?, service: String?, scope: String?, error: String?) {
        self.type = type
        self.realm = realm
        self.service = service
        self.scope = scope
        self.error = error
    }

    init(type: String, values: [String: String]) {
        self.type = type
        self.realm = values["realm"]
        self.service = values["service"]
        self.scope = values["scope"]
        self.error = values["error"]
    }
}

struct ParsedAuthenticateChallenges {
    var challenges: [AuthenticateChallenge] = []
    var hasRejectedBearer = false

    var offersBearer: Bool {
        hasRejectedBearer || challenges.contains { $0.type == "bearer" }
    }
}

extension RegistryClient {
    /// Query parameters for a token request.
    ///
    /// `service` is omitted when the registry's challenge did not supply one. It is an optional
    /// parameter of the Docker token specification, and registries that do not send it in their
    /// challenge do not expect it echoed back.
    internal static func tokenQueryItems(for request: TokenRequest) -> [URLQueryItem] {
        var items = [URLQueryItem(name: "client_id", value: request.clientId)]
        if let service = request.service {
            items.append(URLQueryItem(name: "service", value: service))
        }
        if let scope = request.scope {
            items.append(URLQueryItem(name: "scope", value: scope))
        }
        if request.offlineToken {
            items.append(URLQueryItem(name: "offline_token", value: "true"))
        }
        return items
    }

    /// Fetch an auto token for all subsequent HTTP requests
    /// See https://docs.docker.com/registry/spec/auth/token/
    internal func fetchToken(request: TokenRequest) async throws -> TokenResponse {
        guard var components = URLComponents(string: request.realm) else {
            throw ContainerizationError(.invalidArgument, message: "cannot create URL from \(request.realm)")
        }
        try validateRealm(components)
        components.queryItems = Self.tokenQueryItems(for: request)
        guard let url = components.url?.absoluteString else {
            throw ContainerizationError(.invalidArgument, message: "invalid url \(components.path)")
        }

        var tokenHTTPRequest = HTTPClientRequest(url: url)
        if let credentials = try await authentication?.token() {
            tokenHTTPRequest.headers.add(name: "Authorization", value: credentials)
        }
        let httpResponse = try await tokenClient.execute(tokenHTTPRequest, deadline: .distantFuture)

        guard !(300..<400).contains(httpResponse.status.code) else {
            throw Error.insecureCredentialExchange(message: "authorization server \(request.realm) redirected the token request")
        }
        guard httpResponse.headers[TokenRequest.authenticateHeaderName].isEmpty else {
            throw Error.insecureCredentialExchange(message: "authorization server \(request.realm) issued its own authentication challenge")
        }
        guard httpResponse.status == .ok else {
            let reason = await ErrorResponse.fromResponseBody(httpResponse.body)?.jsonString
            throw Error.invalidStatus(url: url, httpResponse.status, reason: reason)
        }

        let body = try await httpResponse.body.collect(upTo: self.bufferSize)
        var response = try JSONDecoder().decode(TokenResponse.self, from: body)
        response.scope = request.scope ?? ""
        return response
    }

    /// Credentials and bearer tokens are only ever exchanged with an authorization server that
    /// the registry itself demonstrably controls, over TLS.
    internal func validateRealm(_ realm: URLComponents) throws {
        guard let registryHost = base.host, let realmHost = realm.host else {
            throw Error.insecureCredentialExchange(message: "cannot determine registry or authorization server host")
        }
        guard base.scheme == "https", realm.scheme == "https" else {
            throw Error.insecureCredentialExchange(message: "token exchange between \(registryHost) and \(realmHost) requires https on both endpoints")
        }

        let registryDomain = Self.registrableDomain(registryHost)
        let realmDomain = Self.registrableDomain(realmHost)
        if registryDomain != nil || realmDomain != nil {
            guard let registryDomain, let realmDomain, registryDomain == realmDomain else {
                throw Error.insecureCredentialExchange(message: "authorization server \(realmHost) is not in the same registrable domain as registry \(registryHost)")
            }
            return
        }

        guard registryHost.lowercased() == realmHost.lowercased(), base.port ?? 443 == realm.port ?? 443 else {
            throw Error.insecureCredentialExchange(message: "authorization server \(realmHost) does not match registry \(registryHost)")
        }
    }

    /// The last two labels of a fully qualified host name, or `nil` if the host is unqualified or
    /// an IP literal. No public suffix list is consulted, so hosts sharing a multi-label public
    /// suffix (`foo.co.uk`, `bar.co.uk`) compare as related.
    private static func registrableDomain(_ host: String) -> String? {
        if host.contains(":") || (try? IPv4Address(host)) != nil {
            return nil
        }
        let labels = host.lowercased().split(separator: ".", omittingEmptySubsequences: true)
        guard labels.count >= 2 else {
            return nil
        }
        return labels.suffix(2).joined(separator: ".")
    }

    internal func createTokenRequest(parsing authenticateHeaders: [String]) throws -> TokenRequest {
        try createTokenRequest(from: Self.parseWWWAuthenticateHeaders(headers: authenticateHeaders))
    }

    internal func createTokenRequest(from parsed: ParsedAuthenticateChallenges) throws -> TokenRequest {
        guard base.scheme == "https" else {
            throw Error.insecureCredentialExchange(message: "registry \(host()) requested authentication over an insecure connection")
        }
        let headerName = TokenRequest.authenticateHeaderName
        guard parsed.offersBearer else {
            let offeredSchemes = parsed.challenges.map(\.type)
                .filter { $0.wholeMatch(of: Self.httpToken) != nil }
                .joined(separator: ", ")
            throw ContainerizationError(.invalidArgument, message: "missing Bearer challenge in \(headerName) header. Server offered schemes: [\(offeredSchemes)]")
        }
        let bearerChallenges = parsed.challenges.filter { $0.type == "bearer" }
        guard !bearerChallenges.isEmpty else {
            throw ContainerizationError(.invalidArgument, message: "invalid Bearer challenge in \(headerName) header")
        }
        guard let challenge = bearerChallenges.first(where: { $0.realm?.isEmpty == false }), let realm = challenge.realm else {
            throw ContainerizationError(.invalidArgument, message: "cannot parse realm from \(headerName) header")
        }
        return TokenRequest(realm: realm, service: challenge.service, clientId: self.clientID, scope: challenge.scope)
    }

    // RFC 9110, Sections 5.6.2 and 11.1.
    private static var httpToken: Regex<Substring> {
        /[A-Za-z0-9!#$%&'*+.^_`|~-]+/.matchingSemantics(.unicodeScalar)
    }

    internal static func parseWWWAuthenticateHeaders(headers: [String]) -> ParsedAuthenticateChallenges {
        let authParameter = /([^ \t=]+)[ \t]*=[ \t]*(.*)/.matchingSemantics(.unicodeScalar)
        let token68 = #/[A-Za-z0-9._~+/-]+=*/#.matchingSemantics(.unicodeScalar)
        var parsed = ParsedAuthenticateChallenges()

        var scheme: String?
        var parameters: [String: String] = [:]
        var rejected = false

        func finishChallenge() {
            guard let scheme else { return }
            if rejected {
                parsed.hasRejectedBearer = parsed.hasRejectedBearer || scheme == "bearer"
            } else {
                parsed.challenges.append(.init(type: scheme, values: parameters))
            }
        }

        // Repeated fields form one list. A parameter can continue the preceding field's challenge.
        for component in headers.lazy.flatMap(authChallengeComponents) {
            let field = Substring(component.trimmingCharacters(in: .whitespaces))
            guard !field.isEmpty else { continue }

            var parameter = field.wholeMatch(of: authParameter)
            if parameter == nil {
                finishChallenge()
                let parts = field.split(maxSplits: 1) { $0 == " " || $0 == "\t" }
                scheme = parts.first.map { asciiLowercased($0) }
                parameters.removeAll(keepingCapacity: true)
                rejected = false
                guard parts.count == 2 else { continue }
                let payload = parts[1].drop(while: { $0 == " " || $0 == "\t" })
                if payload.wholeMatch(of: token68) != nil { continue }
                parameter = payload.wholeMatch(of: authParameter)
            } else if parameters.isEmpty {
                // A comma can continue a parameter list only after its first name=value pair.
                rejected = true
                continue
            }

            guard let match = parameter,
                match.1.wholeMatch(of: httpToken) != nil,
                let value = authParameterValue(match.2)
            else {
                rejected = true
                continue
            }
            let name = asciiLowercased(match.1)
            guard parameters[name] == nil else {
                rejected = true
                continue
            }
            parameters[name] = value
        }
        finishChallenge()

        return parsed
    }

    /// Commas delimit list elements only outside quoted parameter values.
    private static func authChallengeComponents(_ header: String) -> [Substring] {
        var components: [Substring] = []
        var start = header.startIndex
        var quoted = false
        var escaped = false
        for index in header.unicodeScalars.indices {
            let scalar = header.unicodeScalars[index]
            if escaped {
                escaped = false
            } else if quoted && scalar == "\\" {
                escaped = true
            } else if scalar == "\"" {
                quoted.toggle()
            } else if !quoted && scalar == "," {
                components.append(header[start..<index])
                start = header.unicodeScalars.index(after: index)
            }
        }
        components.append(header[start...])
        return components
    }

    private static func authParameterValue(_ value: Substring) -> String? {
        if value.wholeMatch(of: httpToken) != nil {
            return String(value)
        }
        let quotedString = #/"((?:[^"\\]|\\.)*)"/#.matchingSemantics(.unicodeScalar)
        guard let match = value.wholeMatch(of: quotedString) else { return nil }
        return match.1.replacingOccurrences(of: #"\\(.)"#, with: "$1", options: .regularExpression)
    }

    private static func asciiLowercased(_ token: Substring) -> String {
        let uppercase = UInt8(ascii: "A")...UInt8(ascii: "Z")
        let lowercaseOffset = UInt8(ascii: "a") - UInt8(ascii: "A")
        let bytes = token.utf8.map { byte in
            uppercase.contains(byte) ? byte + lowercaseOffset : byte
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}
