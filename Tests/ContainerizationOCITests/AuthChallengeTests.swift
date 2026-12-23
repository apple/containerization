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

import ContainerizationError
import Foundation
import Testing

@testable import ContainerizationOCI

struct AuthChallengeTests {
    internal struct TestCase: Sendable {
        let input: String
        let expected: AuthenticateChallenge
    }

    private static let testCases: [TestCase] = [
        .init(
            input: """
                Bearer realm="https://domain.io/token",service="domain.io",scope="repository:user/image:pull"
                """,
            expected: .init(type: "bearer", realm: "https://domain.io/token", service: "domain.io", scope: "repository:user/image:pull", error: nil)),
        .init(
            input: """
                Bearer realm="https://foo-bar-registry.com/auth",service="Awesome Registry"
                """,
            expected: .init(type: "bearer", realm: "https://foo-bar-registry.com/auth", service: "Awesome Registry", scope: nil, error: nil)),
        .init(
            input: """
                Bearer realm="users.example.com", scope="create delete"
                """,
            expected: .init(type: "bearer", realm: "users.example.com", service: nil, scope: "create delete", error: nil)),
        .init(
            input: """
                Bearer realm="https://auth.server.io/token",service="registry.server.io"
                """,
            expected: .init(type: "bearer", realm: "https://auth.server.io/token", service: "registry.server.io", scope: nil, error: nil)),
        .init(
            input: """
                Basic realm="Registry Realm"
                """,
            expected: .init(type: "basic", realm: "Registry Realm", service: nil, scope: nil, error: nil)),
        .init(
            input: """
                BASIC realm="Sonatype Nexus Repository Manager"
                """,
            expected: .init(type: "basic", realm: "Sonatype Nexus Repository Manager", service: nil, scope: nil, error: nil)),
        .init(
            input: """
                BEARER Realm="https://auth.example.com/token",Service="registry.example.com",Scope="repository:org/app:pull"
                """,
            expected: .init(type: "bearer", realm: "https://auth.example.com/token", service: "registry.example.com", scope: "repository:org/app:pull", error: nil)),
    ]

    @Test func lowercasesOnlyASCIIInScheme() {
        let challenges = RegistryClient.parseWWWAuthenticateHeaders(headers: [#"BÁSIC ReAlM="Ä Registry""#]).challenges

        #expect(challenges == [.init(type: "bÁsic", realm: "Ä Registry", service: nil, scope: nil, error: nil)])
    }

    @Test(arguments: testCases)
    func parseAuthHeader(testCase: TestCase) throws {
        let challenges = RegistryClient.parseWWWAuthenticateHeaders(headers: [testCase.input]).challenges
        #expect(challenges.count == 1)
        #expect(challenges[0] == testCase.expected)
    }

    @Test func missingBearerErrorOnlyListsValidSchemeNames() {
        let client = RegistryClient(host: "registry.example.com", scheme: "https")
        let challenges = [
            #"BASIC realm="Registry""#,
            #"Example_Auth+1 realm="Registry""#,
            #"Other/Auth realm="Registry""#,
            #"BÁSIC realm="Registry""#,
            "Bad\u{001B}Scheme realm=\"Registry\"",
        ]

        let error = #expect(throws: ContainerizationError.self) {
            try client.createTokenRequest(parsing: challenges)
        }

        #expect(error?.message == "missing Bearer challenge in WWW-Authenticate header. Server offered schemes: [basic, example_auth+1]")
    }

    @Test(arguments: [
        [#"Basic realm="Registry, \"Inc.\"", BEARER   Realm="https://auth.example.com/one", service = registry.example.com"#],
        [#"Basic realm="Registry, \"Inc.\"""#, #"BEARER Realm="https://auth.example.com/one", service = registry.example.com"#],
    ])
    func parsesBasicAndBearerInOrder(headers: [String]) {
        let parsed = RegistryClient.parseWWWAuthenticateHeaders(headers: headers)
        #expect(
            parsed.challenges == [
                .init(type: "basic", realm: #"Registry, "Inc.""#, service: nil, scope: nil, error: nil),
                .init(type: "bearer", realm: "https://auth.example.com/one", service: "registry.example.com", scope: nil, error: nil),
            ])
    }

    @Test func keepsBearerParametersWithinEachChallenge() throws {
        let parsed = RegistryClient.parseWWWAuthenticateHeaders(headers: [
            #"Bearer realm="https://auth.example.com/one", service=first, Bearer realm="https://auth.example.com/two", scope=second"#
        ])
        #expect(
            parsed.challenges == [
                .init(type: "bearer", realm: "https://auth.example.com/one", service: "first", scope: nil, error: nil),
                .init(type: "bearer", realm: "https://auth.example.com/two", service: nil, scope: "second", error: nil),
            ])
        let client = RegistryClient(host: "registry.example.com", scheme: "https")
        #expect(try client.createTokenRequest(from: parsed).realm == "https://auth.example.com/one")
    }

    @Test(arguments: ["realm", "Realm"])
    func rejectsDuplicateParametersAndUsesLaterBearerChallenge(duplicateName: String) throws {
        let parsed = RegistryClient.parseWWWAuthenticateHeaders(headers: [
            #"Bearer realm="https://auth.example.com/one", \#(duplicateName)="https://auth.example.com/two", Bearer realm="https://auth.example.com/three""#
        ])

        #expect(parsed.hasRejectedBearer)
        #expect(parsed.challenges.map(\.realm) == ["https://auth.example.com/three"])
        let client = RegistryClient(host: "registry.example.com", scheme: "https")
        #expect(try client.createTokenRequest(from: parsed).realm == "https://auth.example.com/three")
    }

    @Test func parametersContinueAcrossRepeatedHeaderFields() throws {
        let client = RegistryClient(host: "registry.example.com", scheme: "https")
        let request = try client.createTokenRequest(parsing: [
            #"Bearer realm="https://auth.example.com/token""#,
            #"Service="registry.example.com""#,
        ])

        #expect(request.service == "registry.example.com")
    }

    @Test func rejectsDuplicateRealmAcrossRepeatedHeaderFields() {
        let parsed = RegistryClient.parseWWWAuthenticateHeaders(headers: [
            #"Bearer realm="https://auth.example.com/one""#,
            #"Realm="https://auth.example.com/two""#,
        ])

        #expect(parsed.hasRejectedBearer)
        #expect(parsed.challenges.isEmpty)
    }

    @Test(arguments: ["Bearer", "Bearer YWJjZA=="])
    func rejectsParametersAfterBareSchemeOrToken68(challenge: String) {
        let parsed = RegistryClient.parseWWWAuthenticateHeaders(headers: [
            #"\#(challenge), realm="https://auth.example.com/one", Bearer realm="https://auth.example.com/two""#
        ])

        #expect(parsed.hasRejectedBearer)
        #expect(parsed.challenges.map(\.realm) == ["https://auth.example.com/two"])
    }

    @Test func keepsBareSchemesAndToken68SeparateFromParameters() {
        let parsed = RegistryClient.parseWWWAuthenticateHeaders(headers: [
            #"Unknown, Negotiate YWJjZA==, Bearer realm="https://auth.example.com/token""#
        ])

        #expect(parsed.challenges.map(\.type) == ["unknown", "negotiate", "bearer"])
        #expect(parsed.challenges.map(\.realm) == [nil, nil, "https://auth.example.com/token"])
    }

    /// `service` is an optional parameter of the Docker token specification, so a challenge that
    /// omits it must still yield a usable token request.
    ///
    /// Regression test: Google Artifact Registry's multi-region endpoints answer an
    /// unauthenticated `GET /v2/` with a challenge carrying only `realm`. Requiring `service`
    /// made `container registry login europe-docker.pkg.dev` fail with
    /// "cannot parse service from WWW-Authenticate header".
    @Test func challengeWithoutServiceIsAccepted() throws {
        let client = RegistryClient(host: "europe-docker.pkg.dev", scheme: "https")
        let challenge = #"Bearer realm="https://europe-docker.pkg.dev/v2/token""#

        let request = try client.createTokenRequest(parsing: [challenge])

        #expect(request.realm == "https://europe-docker.pkg.dev/v2/token")
        #expect(request.service == nil)
    }

    /// A challenge that supplies `service` still round-trips it, regardless of scheme or parameter key case.
    @Test(arguments: [
        #"Bearer realm="https://auth.docker.io/token",service="registry.docker.io""#,
        #"BEARER Realm="https://auth.docker.io/token",Service="registry.docker.io""#,
    ])
    func challengeWithServiceIsPreserved(challenge: String) throws {
        let client = RegistryClient(host: "registry-1.docker.io", scheme: "https")

        let request = try client.createTokenRequest(parsing: [challenge])

        #expect(request.realm == "https://auth.docker.io/token")
        #expect(request.service == "registry.docker.io")
    }

    /// An absent `service` is not echoed back to the authorization server as an empty parameter.
    @Test func serviceOmittedFromQueryWhenAbsent() throws {
        let request = TokenRequest(realm: "https://europe-docker.pkg.dev/v2/token", service: nil, clientId: "tests", scope: nil)

        let items = RegistryClient.tokenQueryItems(for: request)

        #expect(!items.contains { $0.name == "service" })
        #expect(items.contains { $0.name == "client_id" && $0.value == "tests" })
    }

    /// A present `service`, and the other optional parameters, still reach the query string.
    @Test func serviceIncludedInQueryWhenPresent() throws {
        let request = TokenRequest(
            realm: "https://auth.docker.io/token",
            service: "registry.docker.io",
            clientId: "tests",
            scope: "repository:user/image:pull",
            offlineToken: true
        )

        let items = RegistryClient.tokenQueryItems(for: request)

        #expect(items.first { $0.name == "service" }?.value == "registry.docker.io")
        #expect(items.first { $0.name == "scope" }?.value == "repository:user/image:pull")
        #expect(items.first { $0.name == "offline_token" }?.value == "true")
    }
}
