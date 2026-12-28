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

@_exported import CoreCgroup
import CoreOCI

extension Cgroup2Manager {
    /// Writes the OCI `resources` to the cgroup.
    public func applyResources(resources: LinuxResources) throws {
        try self.apply(CgroupResources(resources))
    }
}

extension CgroupResources {
    /// The limits in `resources`. The OCI spec uses a negative limit for unlimited.
    init(_ resources: LinuxResources) {
        self.init(unified: resources.unified ?? [:])
        if let memory = resources.memory, let limit = memory.limit {
            self.memoryMax = Self.limit(limit)
        }
        if let cpu = resources.cpu, let quota = cpu.quota, let period = cpu.period {
            self.cpuMax = CPUMax(quota: quota, period: period)
        }
        if let pids = resources.pids {
            self.pidsMax = Self.limit(pids.limit)
        }
    }

    private static func limit(_ value: Int64) -> CgroupLimit {
        if value < 0 {
            return .unlimited
        }
        return .value(value)
    }
}

#endif
