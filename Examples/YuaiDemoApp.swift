import SwiftUI

private final class TodoStore {
    var items: [[String: Any]] = [
        ["id": 1, "title": "Compile .yuai to 709B .ybc bytecode", "done": true],
        ["id": 2, "title": "Render HTML + Terminal TUI from .ybc", "done": true],
        ["id": 3, "title": "Run native SwiftUI on macOS & iOS", "done": false],
        ["id": 4, "title": "Tap any item to toggle via command port", "done": false],
    ]
}

private let fallbackSource = """
schema Todo {
  id: ID
  title: String
  done: Bool
}
source Todos {
  query list(filter: String = "") : List(Todo)
  command toggle(id: ID) : Result(Todo, String)
}
component PortableTodos {
  state filter : String = ""
  style card {
    border: 1px solid gray;
    padding: 1rem;
    gap: 0.75rem;
  }
  style item(done: Bool) {
    color: #{done ? "gray" : "green"};
    text-decoration: #{done ? "line-through" : "none"};
  }
  fun render {
    <Column::card>
      <Heading>"Yuai Portable Todos"</Heading>
      <Input value={filter} onInput={v => filter = v} placeholder="Filter todos..." />
      {when Todos.list(filter: filter) {
        Pending => <Text>"Loading..."</Text>
        Failed(err) => <Text>"Error: #{err}"</Text>
        Ready(todos) =>
          <List>
            {for todo of todos key todo.id {
              <Item::item(todo.done) onClick={Todos.toggle(id: todo.id)}>
                {todo.title}
              </Item>
            }}
          </List>
      }}
    </Column>
  }
}
"""

@main
struct YuaiDemoApp: App {
    @StateObject private var host: YuaiHost
    @State private var statusMessage: String = "Running portable-todos.ybc natively via Rust VM"

    init() {
        let store = TodoStore()
        let bundleData: Data
        if let url = Bundle.main.url(forResource: "portable-todos", withExtension: "ybc"),
           let data = try? Data(contentsOf: url) {
            bundleData = data
        } else {
            bundleData = YuaiHost.compile(source: fallbackSource) ?? Data()
        }

        let todosSource = YuaiSource(
            queries: [
                "list": { args in
                    let q = (args["filter"] as? String ?? "").lowercased()
                    if q.isEmpty { return store.items }
                    return store.items.filter { item in
                        (item["title"] as? String ?? "").lowercased().contains(q)
                    }
                }
            ],
            commands: [
                "toggle": { args in
                    guard let id = args["id"] as? Int else { return NSNull() }
                    if let idx = store.items.firstIndex(where: { ($0["id"] as? Int) == id }) {
                        let done = (store.items[idx]["done"] as? Bool) ?? false
                        store.items[idx]["done"] = !done
                        return store.items[idx]
                    }
                    return NSNull()
                }
            ]
        )

        _host = StateObject(wrappedValue: YuaiHost(
            bundleData: bundleData,
            route: "/",
            sources: ["Todos": todosSource]
        ))
    }

    var body: some Scene {
        WindowGroup {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    YuaiRootView(host: host)

                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(statusMessage)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text("Snapshot: \(host.lastSnapshotSize) bytes")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.tertiary)
                        }
                        Spacer()
                        Button("Snapshot & Restore") {
                            let snap = host.snapshot()
                            host.restore(snapshot: snap)
                            statusMessage = "Restored VM from \(snap.count)B snapshot!"
                        }
                        .font(.caption)
                        .buttonStyle(.bordered)
                    }
                    .padding(.horizontal, 4)
                }
                .padding(20)
            }
            #if os(macOS)
            .frame(minWidth: 460, minHeight: 380)
            #endif
        }
    }
}
