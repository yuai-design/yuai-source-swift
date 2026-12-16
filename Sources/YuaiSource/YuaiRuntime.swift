import Foundation
import Combine
#if canImport(CryptoKit)
import CryptoKit
#endif

/// External data source binding for Swift hosts (mirrors Node.js `createHost` sources).
public struct YuaiSource {
    public typealias QueryHandler = ([String: Any]) -> Any
    public typealias CommandHandler = ([String: Any]) -> Any

    public var queries: [String: QueryHandler]
    public var streams: [String: QueryHandler]
    public var commands: [String: CommandHandler]

    public init(
        queries: [String: QueryHandler] = [:],
        streams: [String: QueryHandler] = [:],
        commands: [String: CommandHandler] = [:]
    ) {
        self.queries = queries
        self.streams = streams
        self.commands = commands
    }
}

/// Server -> Client VM handoff envelope (`yuai-wire/v1`).
public struct YuaiHandoffEnvelope: Codable, Equatable {
    public let version: Int
    public let bundleUrl: String
    public let bundleHash: String?
    public let snapshot: String
    public let bridgeUrl: String
    public let mode: String

    enum CodingKeys: String, CodingKey {
        case version
        case bundleUrl = "bundle_url"
        case bundleHash = "bundle_hash"
        case snapshot
        case bridgeUrl = "bridge_url"
        case mode
    }

    public init(
        version: Int = 1,
        bundleUrl: String,
        bundleHash: String? = nil,
        snapshot: String,
        bridgeUrl: String,
        mode: String = "hydrate"
    ) {
        self.version = version
        self.bundleUrl = bundleUrl
        self.bundleHash = bundleHash
        self.snapshot = snapshot
        self.bridgeUrl = bridgeUrl
        self.mode = mode
    }

    public func toJson() -> String? {
        let encoder = JSONEncoder()
        guard let data = try? encoder.encode(self) else { return nil }
        return String(data: data, encoding: .utf8)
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

    /// `yuai-wire/v1` Server -> Client VM handoff envelope.
    /// Snapshots the live VM, signs with HMAC-SHA256 when `secret` is provided and CryptoKit is available
    /// (else base64-encodes the raw snapshot), and returns `YuaiHandoffEnvelope`.
    public func handoff(
        secret: Data? = nil,
        bundleUrl: String,
        bridgeUrl: String,
        mode: String = "hydrate",
        bundleHash: String? = nil
    ) -> YuaiHandoffEnvelope {
        let raw = self.snapshot()
        let payload: Data
        #if canImport(CryptoKit)
        if let secret, !secret.isEmpty {
            let mac = HMAC<SHA256>.authenticationCode(for: raw, using: SymmetricKey(data: secret))
            var signed = Data(mac)
            signed.append(raw)
            payload = signed
        } else {
            payload = raw
        }
        #else
        payload = raw
        #endif
        return YuaiHandoffEnvelope(
            version: 1,
            bundleUrl: bundleUrl,
            bundleHash: bundleHash,
            snapshot: payload.base64EncodedString(),
            bridgeUrl: bridgeUrl,
            mode: mode
        )
    }

    /// `yuai-wire/v1` Source Bridge batch handler (`POST <bridge_url>`).
    /// Accepts either `[String: Any]` (`{ "requests": [...] }`) or `[[String: Any]]`.
    /// Returns `[String: Any]` (`{ "responses": [...] }`).
    public func handleBridgeBatch(_ requestsOrEnvelope: Any) -> [String: Any] {
        Self.handleBridgeBatch(sources: self.sources, requestsOrEnvelope: requestsOrEnvelope)
    }

    /// `yuai-wire/v1` Source Bridge JSON handler (`POST <bridge_url>`).
    public func handleBridgeBatchJson(_ requestJson: String) -> String {
        guard let data = requestJson.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data)
        else {
            return "{\"responses\":[]}"
        }
        let result = handleBridgeBatch(parsed)
        guard let outData = try? JSONSerialization.data(withJSONObject: result),
              let outStr = String(data: outData, encoding: .utf8)
        else {
            return "{\"responses\":[]}"
        }
        return outStr
    }

    /// Stateless `yuai-wire/v1` Source Bridge batch handler against registered `YuaiSource`s.
    public static func handleBridgeBatch(
        sources: [String: YuaiSource],
        requestsOrEnvelope: Any
    ) -> [String: Any] {
        let requests: [[String: Any]]
        if let arr = requestsOrEnvelope as? [[String: Any]] {
            requests = arr
        } else if let env = requestsOrEnvelope as? [String: Any],
                  let arr = env["requests"] as? [[String: Any]] {
            requests = arr
        } else {
            requests = []
        }

        var responses: [[String: Any]] = []
        for req in requests {
            guard let op = req["op"] as? String else { continue }
            if op == "subscribe" || op == "refresh" {
                let demandId = (req["demand_id"] as? String) ?? ""
                let sourceName = (req["source"] as? String) ?? ""
                let queryName = (req["query"] as? String) ?? ""
                let args = (req["args"] as? [String: Any]) ?? [:]
                if let fn = sources[sourceName]?.queries[queryName] ?? sources[sourceName]?.streams[queryName] {
                    responses.append([
                        "type": "data_result",
                        "demand_id": demandId,
                        "ok": true,
                        "value": fn(args),
                    ])
                } else {
                    responses.append([
                        "type": "data_result",
                        "demand_id": demandId,
                        "ok": false,
                        "value": "Unbound query \(sourceName).\(queryName)",
                    ])
                }
            } else if op == "command" {
                let commandId = (req["command_id"] as? Int) ?? 0
                let sourceName = (req["source"] as? String) ?? ""
                let commandName = (req["command"] as? String) ?? ""
                let args = (req["args"] as? [String: Any]) ?? [:]
                if let fn = sources[sourceName]?.commands[commandName] {
                    responses.append([
                        "type": "command_result",
                        "command_id": commandId,
                        "ok": true,
                        "value": fn(args),
                    ])
                } else {
                    responses.append([
                        "type": "command_result",
                        "command_id": commandId,
                        "ok": false,
                        "value": "Unbound command \(sourceName).\(commandName)",
                    ])
                }
            }
            // `unsubscribe` produces no wire response.
        }
        return ["responses": responses]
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
