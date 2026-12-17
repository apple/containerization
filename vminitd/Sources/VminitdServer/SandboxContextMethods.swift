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

extension Com_Apple_Containerization_Sandbox_V3_SandboxContext.Method.Mount: ProtobufMethod {}
extension Com_Apple_Containerization_Sandbox_V3_SandboxContext.Method.Umount: ProtobufMethod {}
extension Com_Apple_Containerization_Sandbox_V3_SandboxContext.Method.Setenv: ProtobufMethod {}
extension Com_Apple_Containerization_Sandbox_V3_SandboxContext.Method.Getenv: ProtobufMethod {}
extension Com_Apple_Containerization_Sandbox_V3_SandboxContext.Method.Mkdir: ProtobufMethod {}
extension Com_Apple_Containerization_Sandbox_V3_SandboxContext.Method.Sysctl: ProtobufMethod {}
extension Com_Apple_Containerization_Sandbox_V3_SandboxContext.Method.SetTime: ProtobufMethod {}
extension Com_Apple_Containerization_Sandbox_V3_SandboxContext.Method.SetupEmulator: ProtobufMethod {}
extension Com_Apple_Containerization_Sandbox_V3_SandboxContext.Method.WriteFile: ProtobufMethod {}
extension Com_Apple_Containerization_Sandbox_V3_SandboxContext.Method.Copy: ProtobufMethod {}
extension Com_Apple_Containerization_Sandbox_V3_SandboxContext.Method.Stat: ProtobufMethod {}
extension Com_Apple_Containerization_Sandbox_V3_SandboxContext.Method.FilesystemOperation: ProtobufMethod {}
extension Com_Apple_Containerization_Sandbox_V3_SandboxContext.Method.CreateProcess: ProtobufMethod {}
extension Com_Apple_Containerization_Sandbox_V3_SandboxContext.Method.DeleteProcess: ProtobufMethod {}
extension Com_Apple_Containerization_Sandbox_V3_SandboxContext.Method.StartProcess: ProtobufMethod {}
extension Com_Apple_Containerization_Sandbox_V3_SandboxContext.Method.KillProcess: ProtobufMethod {}
extension Com_Apple_Containerization_Sandbox_V3_SandboxContext.Method.WaitProcess: ProtobufMethod {}
extension Com_Apple_Containerization_Sandbox_V3_SandboxContext.Method.ResizeProcess: ProtobufMethod {}
extension Com_Apple_Containerization_Sandbox_V3_SandboxContext.Method.CloseProcessStdin: ProtobufMethod {}
extension Com_Apple_Containerization_Sandbox_V3_SandboxContext.Method.ContainerStatistics: ProtobufMethod {}
extension Com_Apple_Containerization_Sandbox_V3_SandboxContext.Method.ProxyVsock: ProtobufMethod {}
extension Com_Apple_Containerization_Sandbox_V3_SandboxContext.Method.StopVsockProxy: ProtobufMethod {}
extension Com_Apple_Containerization_Sandbox_V3_SandboxContext.Method.IpLinkSet: ProtobufMethod {}
extension Com_Apple_Containerization_Sandbox_V3_SandboxContext.Method.IpAddrAdd: ProtobufMethod {}
extension Com_Apple_Containerization_Sandbox_V3_SandboxContext.Method.IpRouteAddLink: ProtobufMethod {}
extension Com_Apple_Containerization_Sandbox_V3_SandboxContext.Method.IpRouteAddDefault: ProtobufMethod {}
extension Com_Apple_Containerization_Sandbox_V3_SandboxContext.Method.ConfigureDns: ProtobufMethod {}
extension Com_Apple_Containerization_Sandbox_V3_SandboxContext.Method.ConfigureHosts: ProtobufMethod {}
extension Com_Apple_Containerization_Sandbox_V3_SandboxContext.Method.Sync: ProtobufMethod {}
extension Com_Apple_Containerization_Sandbox_V3_SandboxContext.Method.Kill: ProtobufMethod {}
