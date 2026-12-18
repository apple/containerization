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
import GRPCProtobuf
import SwiftProtobuf

/// A gRPC method with protobuf messages, as protoc-gen-grpc-swift generates it.
public protocol ProtobufMethod {
    associatedtype Input: SwiftProtobuf.Message
    associatedtype Output: SwiftProtobuf.Message
    static var descriptor: MethodDescriptor { get }
}

extension RPCRouter {
    /// Registers a handler for a unary method.
    public mutating func registerUnary<Method: ProtobufMethod>(
        _ method: Method.Type,
        handler: @escaping @Sendable (Method.Input, ServerContext) async throws -> Method.Output
    ) {
        registerHandler(
            forMethod: Method.descriptor,
            deserializer: ProtobufDeserializer<Method.Input>(),
            serializer: ProtobufSerializer<Method.Output>(),
            handler: { request, context in
                let single = try await ServerRequest(stream: request)
                let response = try await handler(single.message, context)
                return StreamingServerResponse(single: ServerResponse(message: response))
            }
        )
    }

    /// Registers a handler for a server-streaming method.
    public mutating func registerServerStreaming<Method: ProtobufMethod>(
        _ method: Method.Type,
        handler: @escaping @Sendable (Method.Input, RPCWriter<Method.Output>, ServerContext) async throws -> Void
    ) {
        registerHandler(
            forMethod: Method.descriptor,
            deserializer: ProtobufDeserializer<Method.Input>(),
            serializer: ProtobufSerializer<Method.Output>(),
            handler: { request, context in
                let single = try await ServerRequest(stream: request)
                return StreamingServerResponse { writer in
                    try await handler(single.message, writer, context)
                    return [:]
                }
            }
        )
    }
}
