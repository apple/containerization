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

#if os(Linux)

import CoreSandboxContext
import GRPCCore
import GRPCInProcessTransport
import Logging
import NIOPosix
import Testing
import VminitdCore
import VminitdServer

@Suite
struct InitdRouterTests {
    @Test
    func vminitdRegistersEverySandboxContextMethod() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let initd = Initd(log: Logger(label: "test"), group: group, blockingPool: NIOThreadPool(numberOfThreads: 1))

        let router: RPCRouter<InProcessTransport.Server> = try makeRouter(services: initd.services)

        #expect(Set(router.methods) == Set(Com_Apple_Containerization_Sandbox_V3_SandboxContext.Method.descriptors))
        try await group.shutdownGracefully()
    }
}

#endif
