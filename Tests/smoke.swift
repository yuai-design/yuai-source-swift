import Foundation

private func collectText(_ nodes: [YuaiNode]) -> String {
    var parts: [String] = []
    for node in nodes {
        if node.kind == "text", let text = node.text, !text.isEmpty {
            parts.append(text)
        } else if let children = node.children {
            let sub = collectText(children)
            if !sub.isEmpty {
                parts.append(sub)
            }
        }
    }
    return parts.joined(separator: " ")
}

private func findTagId(_ nodes: [YuaiNode], tag: String) -> UInt32? {
    for node in nodes {
        if node.tag == tag {
            return node.id
        }
        if let children = node.children, let found = findTagId(children, tag: tag) {
            return found
        }
    }
    return nil
}

private func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

@main
@MainActor
struct YuaiSwiftSmokeTest {
    static func main() {
        let src = """
        use generic.*
        source Greeter {
          query greeting(name: String) : String
          command rename(next: String) : Result(String, String) invalidates [greeting]
        }

        component Main {
          signal greeting => Greeter.greeting(name: "Swift")
          signal rename = Greeter.rename

          render {
            <Column>
              {when greeting {
                Ready(msg) => <Text>{msg}</Text>
              }}
              <Button onClick={rename(next: "Chris")}>"Rename"</Button>
            </Column>
          }
        }
        """

        guard let bundle = YuaiHost.compile(source: src), !bundle.isEmpty else {
            fputs("FAIL: YuaiHost.compile returned nil or empty\n", stderr)
            exit(1)
        }

        var prefix = "Hello"
        let greeter = YuaiSource(
            queries: [
                "greeting": { args in
                    let name = (args["name"] as? String) ?? ""
                    return "\(prefix) \(name)"
                }
            ],
            commands: [
                "rename": { args in
                    let next = (args["next"] as? String) ?? ""
                    prefix = "Hi \(next)"
                    return prefix
                }
            ]
        )

        let host = YuaiHost(bundleData: bundle, sources: ["Greeter": greeter])
        let initialText = collectText(host.nodes)
        check(initialText.contains("Hello Swift"), "Expected 'Hello Swift', got '\(initialText)'")

        guard let btnId = findTagId(host.nodes, tag: "Button") else {
            fputs("FAIL: Button node not found\n", stderr)
            exit(1)
        }

        host.sendUserEvent(nodeId: btnId, event: "click")
        let updatedText = collectText(host.nodes)
        check(updatedText.contains("Hi Chris Swift"), "Expected 'Hi Chris Swift', got '\(updatedText)'")

        let snap = host.snapshot()
        check(!snap.isEmpty, "Expected non-empty snapshot")

        let secret = Data("secret-key".utf8)
        let env = host.handoff(
            secret: secret,
            bundleUrl: "/assets/app.ybc",
            bridgeUrl: "/_yuai/bridge"
        )
        check(env.version == 1, "Expected handoff version 1")
        check(env.bundleUrl == "/assets/app.ybc", "Unexpected bundleUrl")
        check(env.bridgeUrl == "/_yuai/bridge", "Unexpected bridgeUrl")
        check(env.mode == "hydrate", "Unexpected mode")
        guard let decodedSigned = Data(base64Encoded: env.snapshot), decodedSigned.count > snap.count else {
            fputs("FAIL: Expected signed base64 snapshot larger than raw snapshot\n", stderr)
            exit(1)
        }
        guard let envJson = env.toJson(), envJson.contains("\"version\":1"), envJson.contains("\"mode\":\"hydrate\"") else {
            fputs("FAIL: Invalid handoff JSON\n", stderr)
            exit(1)
        }

        host.restore(snapshot: snap)
        let restoredText = collectText(host.nodes)
        check(restoredText.contains("Hi Chris Swift"), "Expected 'Hi Chris Swift' after restore, got '\(restoredText)'")

        let batchRes = host.handleBridgeBatch([
            "requests": [
                [
                    "op": "subscribe",
                    "demand_id": "d-1",
                    "source": "Greeter",
                    "query": "greeting",
                    "args": ["name": "Client"],
                ],
                [
                    "op": "command",
                    "command_id": 7,
                    "source": "Greeter",
                    "command": "rename",
                    "args": ["next": "Wire"],
                ],
                [
                    "op": "refresh",
                    "demand_id": "d-1",
                    "source": "Greeter",
                    "query": "greeting",
                    "args": ["name": "Client"],
                ],
                [
                    "op": "unsubscribe",
                    "demand_id": "d-1",
                ],
            ]
        ])

        guard let responses = batchRes["responses"] as? [[String: Any]], responses.count == 3 else {
            fputs("FAIL: Expected 3 bridge responses, got \(batchRes)\n", stderr)
            exit(1)
        }
        check((responses[0]["type"] as? String) == "data_result", "Expected data_result at index 0")
        check((responses[0]["ok"] as? Bool) == true, "Expected ok=true at index 0")
        check((responses[0]["value"] as? String) == "Hi Chris Client", "Unexpected response[0]: \(responses[0])")

        check((responses[1]["type"] as? String) == "command_result", "Expected command_result at index 1")
        check((responses[1]["command_id"] as? Int) == 7, "Unexpected command_id at index 1")
        check((responses[1]["ok"] as? Bool) == true, "Expected ok=true at index 1")
        check((responses[1]["value"] as? String) == "Hi Wire", "Unexpected response[1]: \(responses[1])")

        check((responses[2]["type"] as? String) == "data_result", "Expected data_result at index 2")
        check((responses[2]["ok"] as? Bool) == true, "Expected ok=true at index 2")
        check((responses[2]["value"] as? String) == "Hi Wire Client", "Unexpected response[2]: \(responses[2])")

        print("PASS: Swift YuaiHost + handoff + handleBridgeBatch verified.")
    }
}
