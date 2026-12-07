import Foundation

@main
enum DesktopChecklistTests {
    static func main() throws {
        let draft = ChatChecklist.Draft(title: "  К релизу ", text: "\n  Записать интро \r\n\nПроверить звук\n")
        precondition(draft.valid && draft.title == "К релизу" && draft.items == ["Записать интро", "Проверить звук"])
        precondition(ChatChecklist.Draft(title: "", text: "Задача").valid)
        precondition(!ChatChecklist.Draft(title: "", text: " \t\n").valid)
        precondition(!ChatChecklist.Draft(title: "", text: String(repeating: "я", count: 121)).valid)
        precondition(!ChatChecklist.Draft(title: "", text: String(repeating: "Дело\n", count: 21)).valid)

        let data = Data(#"{"title":"К релизу","revision":2,"items":[{"text":"Интро","done":true},{"text":"Звук","done":false}]}"#.utf8)
        let state = try JSONDecoder().decode(ChatChecklist.self, from: data)
        precondition(state.completed == 1 && state.revision == 2)
        let request = ChatChecklist.Request(op: "toggle", seq: 12, item: 0, done: false)
        let wire = try JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any]
        precondition(wire?["op"] as? String == "toggle" && wire?["item"] as? Int == 0 && wire?["done"] as? Bool == false)
        print("Desktop checklist draft and wire passed")
    }
}
