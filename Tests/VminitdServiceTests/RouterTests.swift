//===----------------------------------------------------------------------===//
// Copyright © 2026 Apple Inc. and the Containerization project authors.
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

import CoreSandboxContext
import GRPCCore
import GRPCInProcessTransport
import Testing
import VminitdServer

private typealias GetenvRequest = Com_Apple_Containerization_Sandbox_V3_GetenvRequest
private typealias GetenvResponse = Com_Apple_Containerization_Sandbox_V3_GetenvResponse
private typealias MkdirRequest = Com_Apple_Containerization_Sandbox_V3_MkdirRequest
private typealias MkdirResponse = Com_Apple_Containerization_Sandbox_V3_MkdirResponse
private typealias CopyRequest = Com_Apple_Containerization_Sandbox_V3_CopyRequest
private typealias CopyResponse = Com_Apple_Containerization_Sandbox_V3_CopyResponse

/// Answers Getenv with the requested key as the value.
private struct GetenvEcho: RegistrableRPCService {
    func registerMethods<Transport: ServerTransport>(with router: inout RPCRouter<Transport>) {
        router.registerUnary(SandboxContext.Method.Getenv.self) { (request: GetenvRequest, _) in
            GetenvResponse.with { $0.value = request.key }
        }
    }
}

/// Answers Mkdir with an empty response.
private struct MkdirService: RegistrableRPCService {
    func registerMethods<Transport: ServerTransport>(with router: inout RPCRouter<Transport>) {
        router.registerUnary(SandboxContext.Method.Mkdir.self) { (_: MkdirRequest, _) in
            MkdirResponse()
        }
    }
}

/// Answers Copy with a metadata response and then a complete response.
private struct CopyStream: RegistrableRPCService {
    func registerMethods<Transport: ServerTransport>(with router: inout RPCRouter<Transport>) {
        router.registerServerStreaming(SandboxContext.Method.Copy.self) { (_: CopyRequest, writer: RPCWriter<CopyResponse>, _) in
            try await writer.write(CopyResponse.with { $0.status = .metadata })
            try await writer.write(CopyResponse.with { $0.status = .complete })
        }
    }
}

@Suite
struct RouterTests {
    @Test
    func aUnaryHandlerAnswersItsMethod() async throws {
        let value = try await withClient(services: [GetenvEcho()]) { client in
            try await client.getenv(GetenvRequest.with { $0.key = "PATH" }).value
        }
        #expect(value == "PATH")
    }

    @Test
    func aServerStreamingHandlerSendsEveryMessage() async throws {
        let statuses = try await withClient(services: [CopyStream()]) { client in
            try await client.copy(request: ClientRequest(message: CopyRequest())) { response in
                var statuses: [CopyResponse.Status] = []
                for try await message in response.messages {
                    statuses.append(message.status)
                }
                return statuses
            }
        }
        #expect(statuses == [.metadata, .complete])
    }

    @Test
    func aMethodNoServiceRegistersIsUnimplemented() async throws {
        let error = try await withClient(services: [GetenvEcho()]) { client in
            await #expect(throws: RPCError.self) {
                _ = try await client.mkdir(MkdirRequest())
            }
        }
        #expect(error?.code == .unimplemented)
    }

    @Test
    func theRouterHasTheMethodsOfEveryService() throws {
        let router: RPCRouter<InProcessTransport.Server> = try makeRouter(services: [GetenvEcho(), MkdirService()])
        let expected: Set<MethodDescriptor> = [SandboxContext.Method.Getenv.descriptor, SandboxContext.Method.Mkdir.descriptor]
        #expect(Set(router.methods) == expected)
    }

    @Test
    func twoServicesWithTheSameMethodThrow() {
        #expect(throws: DuplicateMethodError(method: SandboxContext.Method.Getenv.descriptor)) {
            let _: RPCRouter<InProcessTransport.Server> = try makeRouter(services: [GetenvEcho(), MkdirService(), GetenvEcho()])
        }
    }
}
