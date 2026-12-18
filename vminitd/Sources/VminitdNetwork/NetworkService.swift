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

import CoreNetlink
import CoreNetwork
import CoreSandboxContext
import Foundation
import GRPCCore
import Logging
import VminitdServer

/// Serves the SandboxContext methods that configure the guest network:
/// IpLinkSet, IpAddrAdd, IpRouteAddLink, IpRouteAddDefault, ConfigureDns and ConfigureHosts.
public struct NetworkService: RegistrableRPCService {
    let log: Logger

    public init(log: Logger) {
        self.log = log
    }

    public func registerMethods<Transport: ServerTransport>(with router: inout RPCRouter<Transport>) {
        typealias Method = Com_Apple_Containerization_Sandbox_V3_SandboxContext.Method
        router.registerUnary(Method.IpLinkSet.self) { try await self.ipLinkSet(request: $0, context: $1) }
        router.registerUnary(Method.IpAddrAdd.self) { try await self.ipAddrAdd(request: $0, context: $1) }
        router.registerUnary(Method.IpRouteAddLink.self) { try await self.ipRouteAddLink(request: $0, context: $1) }
        router.registerUnary(Method.IpRouteAddDefault.self) { try await self.ipRouteAddDefault(request: $0, context: $1) }
        router.registerUnary(Method.ConfigureDns.self) { try await self.configureDns(request: $0, context: $1) }
        router.registerUnary(Method.ConfigureHosts.self) { try await self.configureHosts(request: $0, context: $1) }
    }

    func ipLinkSet(
        request: Com_Apple_Containerization_Sandbox_V3_IpLinkSetRequest, context: GRPCCore.ServerContext
    ) async throws -> Com_Apple_Containerization_Sandbox_V3_IpLinkSetResponse {
        log.debug(
            "ipLinkSet",
            metadata: [
                "interface": "\(request.interface)",
                "up": "\(request.up)",
            ])

        do {
            let socket = try DefaultNetlinkSocket()
            let session = NetlinkSession(socket: socket, log: log)
            let mtuValue: UInt32? = request.hasMtu ? request.mtu : nil
            try session.linkSet(interface: request.interface, up: request.up, mtu: mtuValue)
        } catch {
            log.error(
                "ipLinkSet",
                metadata: [
                    "error": "\(error)"
                ])
            throw RPCError(code: .internalError, message: "ipLinkSet", cause: error)
        }

        return .init()
    }

    func ipAddrAdd(
        request: Com_Apple_Containerization_Sandbox_V3_IpAddrAddRequest, context: GRPCCore.ServerContext
    ) async throws -> Com_Apple_Containerization_Sandbox_V3_IpAddrAddResponse {
        log.debug(
            "ipAddrAdd",
            metadata: [
                "interface": "\(request.interface)",
                "ipv4Address": "\(request.ipv4Address)",
                "ipv6Address": "\(request.hasIpv6Address ? request.ipv6Address : "<none>")",
            ])

        do {
            let socket = try DefaultNetlinkSocket()
            let session = NetlinkSession(socket: socket, log: log)
            let ipv4Address = try CIDRv4(request.ipv4Address)
            try session.addressAdd(interface: request.interface, ipv4Address: ipv4Address)
            if request.hasIpv6Address {
                // Suppress SLAAC on this interface before adding the static
                // address: the host would provide a static IPv6 config, this
                // auto-derived IPv6 config would compete with the static one.
                let confPath = URL(fileURLWithPath: "/proc/sys/net/ipv6/conf/\(request.interface)")
                for key in ["accept_ra", "autoconf"] {
                    let setting = confPath.appendingPathComponent(key)
                    do {
                        let fh = try FileHandle(forWritingTo: setting)
                        defer { try? fh.close() }
                        try fh.write(contentsOf: Data("0".utf8))
                    } catch {
                        log.warning(
                            "ipAddrAdd: failed to disable IPv6 auto-configuration",
                            metadata: [
                                "path": "\(setting.path)",
                                "error": "\(error)",
                            ])
                    }
                }

                let ipv6Address = try CIDRv6(request.ipv6Address)
                try session.addressAdd(interface: request.interface, ipv6Address: ipv6Address)
            }
        } catch {
            log.error(
                "ipAddrAdd",
                metadata: [
                    "error": "\(error)"
                ])
            throw RPCError(code: .internalError, message: "ipAddrAdd", cause: error)
        }

        return .init()
    }

    func ipRouteAddLink(
        request: Com_Apple_Containerization_Sandbox_V3_IpRouteAddLinkRequest, context: GRPCCore.ServerContext
    ) async throws -> Com_Apple_Containerization_Sandbox_V3_IpRouteAddLinkResponse {
        log.debug(
            "ipRouteAddLink",
            metadata: [
                "interface": "\(request.interface)",
                "dstIpv4Addr": "\(request.dstIpv4Addr)",
                "srcIpv4Addr": "\(request.srcIpv4Addr)",
                "dstIpv6Addr": "\(request.hasDstIpv6Addr ? request.dstIpv6Addr : "<none>")",
                "srcIpv6Addr": "\(request.hasSrcIpv6Addr ? request.srcIpv6Addr : "<none>")",
            ])

        guard !request.dstIpv4Addr.isEmpty || request.hasDstIpv6Addr else {
            throw RPCError(
                code: .invalidArgument,
                message: "ipRouteAddLink requires at least one of dstIpv4Addr or dstIpv6Addr"
            )
        }

        do {
            let socket = try DefaultNetlinkSocket()
            let session = NetlinkSession(socket: socket, log: log)
            if !request.dstIpv4Addr.isEmpty {
                let dstIpv4Addr = try CIDRv4(request.dstIpv4Addr)
                let srcIpv4Addr = request.srcIpv4Addr.isEmpty ? nil : try IPv4Address(request.srcIpv4Addr)
                try session.routeAdd(
                    interface: request.interface,
                    dstIpv4Addr: dstIpv4Addr,
                    srcIpv4Addr: srcIpv4Addr
                )
            }
            if request.hasDstIpv6Addr {
                let dstIpv6Addr = try CIDRv6(request.dstIpv6Addr)
                let srcIpv6Addr = request.hasSrcIpv6Addr ? try IPv6Address(request.srcIpv6Addr) : nil
                try session.routeAdd(
                    interface: request.interface,
                    dstIpv6Addr: dstIpv6Addr,
                    srcIpv6Addr: srcIpv6Addr
                )
            }
        } catch {
            log.error(
                "ipRouteAddLink",
                metadata: [
                    "error": "\(error)"
                ])
            throw RPCError(code: .internalError, message: "ipRouteAddLink", cause: error)
        }

        return .init()
    }

    func ipRouteAddDefault(
        request: Com_Apple_Containerization_Sandbox_V3_IpRouteAddDefaultRequest,
        context: GRPCCore.ServerContext
    ) async throws -> Com_Apple_Containerization_Sandbox_V3_IpRouteAddDefaultResponse {
        log.debug(
            "ipRouteAddDefault",
            metadata: [
                "interface": "\(request.interface)",
                "ipv4Gateway": "\(request.ipv4Gateway)",
                "ipv6Gateway": "\(request.hasIpv6Gateway ? request.ipv6Gateway : "<none>")",
            ])

        do {
            let socket = try DefaultNetlinkSocket()
            let session = NetlinkSession(socket: socket, log: log)
            if !request.ipv4Gateway.isEmpty {
                let ipv4Gateway = try IPv4Address(request.ipv4Gateway)
                try session.routeAddDefault(interface: request.interface, ipv4Gateway: ipv4Gateway)
            } else if !request.hasIpv6Gateway {
                // No v4 gateway and no v6 either: install a v4 default route
                // with no gateway (preserves pre-IPv6 behavior).
                try session.routeAddDefault(interface: request.interface, ipv4Gateway: nil)
            }
            if request.hasIpv6Gateway {
                let ipv6Gateway = try IPv6Address(request.ipv6Gateway)
                try session.routeAddDefault(interface: request.interface, ipv6Gateway: ipv6Gateway)
            }
        } catch {
            log.error(
                "ipRouteAddDefault",
                metadata: [
                    "error": "\(error)"
                ])
            throw RPCError(code: .internalError, message: "ipRouteAddDefault", cause: error)
        }

        return .init()
    }

    func configureDns(
        request: Com_Apple_Containerization_Sandbox_V3_ConfigureDnsRequest,
        context: GRPCCore.ServerContext
    ) async throws -> Com_Apple_Containerization_Sandbox_V3_ConfigureDnsResponse {
        let domain = request.hasDomain ? request.domain : nil
        log.debug(
            "configureDns",
            metadata: [
                "location": "\(request.location)",
                "nameservers": "\(request.nameservers)",
                "domain": "\(domain ?? "")",
                "searchDomains": "\(request.searchDomains)",
                "options": "\(request.options)",
            ])

        do {
            let etc = URL(fileURLWithPath: request.location).appendingPathComponent("etc")
            try FileManager.default.createDirectory(atPath: etc.path, withIntermediateDirectories: true)
            let resolvConf = etc.appendingPathComponent("resolv.conf")
            let config = DNS(
                nameservers: request.nameservers,
                domain: domain,
                searchDomains: request.searchDomains,
                options: request.options
            )
            let text = config.resolvConf
            log.debug("writing to path \(resolvConf.path) \(text)")
            try text.write(toFile: resolvConf.path, atomically: true, encoding: .utf8)
            log.debug("wrote resolver configuration", metadata: ["path": "\(resolvConf.path)"])
        } catch {
            log.error(
                "configureDns",
                metadata: [
                    "error": "\(error)"
                ])
            throw RPCError(code: .internalError, message: "configureDns", cause: error)
        }

        return .init()
    }

    func configureHosts(
        request: Com_Apple_Containerization_Sandbox_V3_ConfigureHostsRequest,
        context: GRPCCore.ServerContext
    ) async throws -> Com_Apple_Containerization_Sandbox_V3_ConfigureHostsResponse {
        log.debug(
            "configureHosts",
            metadata: [
                "location": "\(request.location)"
            ])

        do {
            let etc = URL(fileURLWithPath: request.location).appendingPathComponent("etc")
            try FileManager.default.createDirectory(atPath: etc.path, withIntermediateDirectories: true)
            let hostsPath = etc.appendingPathComponent("hosts")

            let config = request.toCZHosts()
            let text = config.hostsFile
            try text.write(toFile: hostsPath.path, atomically: true, encoding: .utf8)

            log.debug("wrote /etc/hosts configuration", metadata: ["path": "\(hostsPath.path)"])
        } catch {
            log.error(
                "configureHosts",
                metadata: [
                    "error": "\(error)"
                ])
            throw RPCError(code: .internalError, message: "configureHosts", cause: error)
        }

        return .init()
    }
}

extension Com_Apple_Containerization_Sandbox_V3_ConfigureHostsRequest {
    func toCZHosts() -> Hosts {
        let entries = self.entries.map {
            Hosts.Entry(
                ipAddress: $0.ipAddress,
                hostnames: $0.hostnames,
                comment: $0.hasComment ? $0.comment : nil
            )
        }
        return Hosts(
            entries: entries,
            comment: self.hasComment ? self.comment : nil
        )
    }
}

#endif
