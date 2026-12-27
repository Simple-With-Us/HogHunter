import Foundation

/// Builds display-only roles from the existing phone companion trust gate.
enum CloudWidgetPairedAdapter {
    static func hosts(from fetched: CompanionSnapshot, now: Date = Date()) -> [CloudWidgetHost] {
        let snapshot = fetched.widgetCopy()
        var hosts = [CloudWidgetHost(
            id: CloudWidgetHost.macRole, name: "Paired Mac", sampledAt: snapshot.sampledAt,
            cpu: snapshot.hasBaseline ? CloudWidgetHost.percentage(snapshot.pulse.cpuPercent) : nil,
            memory: CloudWidgetHost.percentage(snapshot.pulse.memoryPercent),
            disk: CloudWidgetHost.percentage(snapshot.storage?.usedPercent),
            state: .current)]
        if let server = snapshot.server, server.resolvedState(now: now) != .notConfigured {
            let state: CloudWidgetHost.State
            switch server.resolvedState(now: now) {
            case .ok: state = .current
            case .stale: state = .stale
            case .error: state = .offline
            case .noReading: state = .waiting
            case .notConfigured: return hosts
            }
            hosts.append(CloudWidgetHost(id: CloudWidgetHost.serverRole, name: "Paired Server", sampledAt: server.generatedAt,
                cpu: CloudWidgetHost.percentage(server.cpu?.percent), memory: CloudWidgetHost.percentage(server.memory?.percent),
                disk: nil, state: state, validUntil: server.generatedAt?.addingTimeInterval(CompanionServerStatus.staleAfter)))
        }
        return hosts
    }
}
