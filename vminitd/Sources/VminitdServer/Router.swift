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

import GRPCCore

/// Two services registered a handler for the same method.
public struct DuplicateMethodError: Error, Equatable {
    public let method: MethodDescriptor

    public init(method: MethodDescriptor) {
        self.method = method
    }
}

/// Returns a router with the methods of every service in `services`.
/// Throws `DuplicateMethodError` if two services register the same method.
/// Calls each service's `registerMethods` twice, so it must register the same methods every time.
public func makeRouter<Transport: ServerTransport>(services: [any RegistrableRPCService]) throws -> RPCRouter<Transport> {
    var router = RPCRouter<Transport>()
    for service in services {
        var serviceRouter = RPCRouter<Transport>()
        service.registerMethods(with: &serviceRouter)
        for method in serviceRouter.methods {
            if router.hasHandler(forMethod: method) {
                throw DuplicateMethodError(method: method)
            }
        }
        service.registerMethods(with: &router)
    }
    return router
}
