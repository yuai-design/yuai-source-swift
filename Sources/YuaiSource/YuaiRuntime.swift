import Foundation
import Combine

/// External data source binding for Swift hosts (mirrors Node.js `createHost` sources).
public struct YuaiSource {
    public typealias QueryHandler = ([String: Any]) -> Any
    public typealias CommandHandler = ([String: Any]) -> Any

    public var queries: [String: QueryHandler]
    public var commands: [String: CommandHandler]

    public init(
        queries: [String: QueryHandler] = [:],
        commands: [String: CommandHandler] = [:]
    ) {
        self.queries = queries
        self.commands = commands
    }
}

public struct YuaiNode: Identifiable, Decodable {
    public let id: UInt32
    public let kind: String
    public let tag: String?
    public let text: String?
    public let styleId: String?
    public let styleProps: [String: String]?
    public let attrs: [String: String]?
    public let events: [String]?
    public let children: [YuaiNode]?

    enum CodingKeys: String, CodingKey {
        case id, kind, tag, text, attrs, events, children
        case styleId = "style_id"
        case styleProps = "style_props"
    }
}

private struct TreeSnapshotPayload: Decodable {
    let nodes: [YuaiNode]
    let styles: [String: [String: String]]
}

/// Shared native Apple host (macOS & iOS) driving the Rust `yuai` bytecode VM via C FFI.
@MainActor
public final class YuaiHost: ObservableObject {
    @Published public private(set) var nodes: [YuaiNode] = []
    @Published public private(set) var styles: [String: [String: String]] = [:]
    @Published public private(set) var lastSnapshotSize: Int = 0

    private let bundleData: Data
    private let sources: [String: YuaiSource]
    private var vm: OpaquePointer?

    public init(
        bundleData: Data,
        route: String = "/",
        sources: [String: YuaiSource] = [:]
    ) {
        self.bundleData = bundleData
        self.sources = sources
        self.boot(route: route)
    }

    deinit {
        if let vm {
            yuai_vm_free(vm)
        }
    }

    public static func compile(source: String) -> Data? {
        let utf8 = Array(source.utf8)
        var outLen: Int = 0
        guard let ptr = utf8.withUnsafeBufferPointer({ buf in
            yuai_compile(buf.baseAddress, buf.count, &outLen)
        }) else {
            return nil
        }
        let data = Data(bytes: ptr, count: outLen)
        yuai_bytes_free(ptr, outLen)
        return data
    }

    private func boot(route: String) {
        let routeJson = "{\"path\":\"\(route)\",\"params\":{}}"
        var batchPtr: UnsafeMutablePointer<CChar>?
        let handle = bundleData.withUnsafeBytes { raw in
            routeJson.withCString { cRoute in
                yuai_vm_init(
                    raw.bindMemory(to: UInt8.self).baseAddress,
                    bundleData.count,
                    cRoute,
                    &batchPtr
                )
            }
        }
        self.vm = handle
        // Announce native Apple output port target immediately after init
        #if os(iOS)
        let targetDict: [String: Any] = [
            "type": "target_changed",
            "target": [
                "port": "ios",
                "form": "mobile",
                "scheme": "light",
                "width": 393,
                "capabilities": ["touch", "safe_area", "rich_layout"],
            ],
        ]
        #else
        let targetDict: [String: Any] = [
            "type": "target_changed",
            "target": [
                "port": "macos",
                "form": "desktop",
                "scheme": "light",
                "width": 1200,
                "capabilities": ["hover", "pointer", "rich_layout"],
            ],
        ]
        #endif
        if let targetBatch = dispatchDict(targetDict) {
            resolveOutputs(initialBatchJson: targetBatch)
        }
        if let batchPtr {
            let batchJson = String(cString: batchPtr)
            yuai_string_free(batchPtr)
            resolveOutputs(initialBatchJson: batchJson)
        }
        syncTree()
    }

    public func sendUserEvent(nodeId: UInt32, event: String, payload: Any = NSNull()) {
        let dict: [String: Any] = [
            "type": "user_event",
            "node_id": nodeId,
            "event": event,
            "payload": payload,
        ]
        if let batchJson = dispatchDict(dict) {
            resolveOutputs(initialBatchJson: batchJson)
            syncTree()
        }
    }

    public func snapshot() -> Data {
        guard let vm else { return Data() }
        var len: Int = 0
        guard let ptr = yuai_vm_snapshot(vm, &len) else { return Data() }
        let data = Data(bytes: ptr, count: len)
        yuai_bytes_free(ptr, len)
        self.lastSnapshotSize = data.count
        return data
    }

    public func restore(snapshot: Data) {
        if let vm {
            yuai_vm_free(vm)
        }
        let handle = bundleData.withUnsafeBytes { bRaw in
            snapshot.withUnsafeBytes { sRaw in
                yuai_vm_restore(
                    bRaw.bindMemory(to: UInt8.self).baseAddress,
                    bundleData.count,
                    sRaw.bindMemory(to: UInt8.self).baseAddress,
                    snapshot.count
                )
            }
        }
        self.vm = handle
        syncTree()
    }

    public func resolvedStyles(for node: YuaiNode) -> [String: String] {
        var merged: [String: String] = [:]
        if let sid = node.styleId, let base = styles[sid] {
            for (k, v) in base {
                merged[k] = v
            }
        }
        if let dyn = node.styleProps {
            for (k, v) in dyn {
                merged[k] = v
            }
        }
        return merged
    }

    private func dispatchDict(_ dict: [String: Any]) -> String? {
        guard let vm,
              let data = try? JSONSerialization.data(withJSONObject: dict),
              let json = String(data: data, encoding: .utf8)
        else { return nil }
        guard let outPtr = json.withCString({ yuai_vm_dispatch(vm, $0) }) else {
            return nil
        }
        let out = String(cString: outPtr)
        yuai_string_free(outPtr)
        return out
    }

    private func resolveOutputs(initialBatchJson: String) {
        var currentBatchJson = initialBatchJson

        for _ in 0..<8 {
            guard let data = currentBatchJson.data(using: .utf8),
                  let batch = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { break }

            var didWork = false

            // 1. Run outbound commands and refresh active queries after mutations
            if let commands = batch["commands"] as? [[String: Any]], !commands.isEmpty {
                for cmd in commands {
                    guard let cmdId = cmd["command_id"] as? Int,
                          let source = cmd["source"] as? String,
                          let command = cmd["command"] as? String
                    else { continue }
                    let args = (cmd["args"] as? [String: Any]) ?? [:]
                    if let fn = sources[source]?.commands[command] {
                        let result = fn(args)
                        _ = dispatchDict([
                            "type": "command_result",
                            "command_id": cmdId,
                            "ok": true,
                            "value": result,
                        ])
                        didWork = true
                    }
                }
                if didWork {
                    refreshActiveDemands()
                }
            }

            // 2. Fulfill any newly subscribed demands
            let demands = (batch["demands"] as? [[String: Any]]) ?? []
            let subs = demands.filter { ($0["op"] as? String) == "subscribe" }
            if subs.isEmpty {
                break
            }

            var lastJson: String?
            for sub in subs {
                guard let demandId = sub["demand_id"] as? String,
                      let source = sub["source"] as? String,
                      let query = sub["query"] as? String
                else { continue }
                let args = (sub["args"] as? [String: Any]) ?? [:]
                let value: Any
                let ok: Bool
                if let fn = sources[source]?.queries[query] {
                    value = fn(args)
                    ok = true
                } else {
                    value = "Unbound query \(source).\(query)"
                    ok = false
                }
                lastJson = dispatchDict([
                    "type": "data_result",
                    "demand_id": demandId,
                    "ok": ok,
                    "value": value,
                ])
            }

            if let lastJson {
                currentBatchJson = lastJson
            } else {
                break
            }
        }
    }

    private func refreshActiveDemands() {
        guard let vm, let ptr = yuai_vm_tree_json(vm) else { return }
        let json = String(cString: ptr)
        yuai_string_free(ptr)
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let active = obj["active_demands"] as? [[String: Any]]
        else { return }

        for d in active {
            guard let demandId = d["demand_id"] as? String,
                  let source = d["source"] as? String,
                  let query = d["query"] as? String
            else { continue }
            let args = (d["args"] as? [String: Any]) ?? [:]
            if let fn = sources[source]?.queries[query] {
                let value = fn(args)
                _ = dispatchDict([
                    "type": "data_result",
                    "demand_id": demandId,
                    "ok": true,
                    "value": value,
                ])
            }
        }
    }

    private func syncTree() {
        guard let vm, let ptr = yuai_vm_tree_json(vm) else { return }
        let json = String(cString: ptr)
        yuai_string_free(ptr)
        guard let data = json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(TreeSnapshotPayload.self, from: data)
        else { return }
        self.nodes = decoded.nodes
        self.styles = decoded.styles
        _ = self.snapshot()
    }
}
