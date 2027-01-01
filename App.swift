import SwiftUI
import UIKit
import Security

// MARK: - App

@main
struct MiniCodeApp: App {
    @StateObject private var store = Store()
    var body: some Scene {
        WindowGroup {
            TabView {
                NavigationStack { ProjectView() }
                    .tabItem { Label("Проект", systemImage: "folder.fill") }
                NavigationStack { ChatView() }
                    .tabItem { Label("ИИ чат", systemImage: "bubble.left.and.bubble.right.fill") }
                NavigationStack { BuildView() }
                    .tabItem { Label("Run", systemImage: "play.fill") }
                NavigationStack { ProfileView() }
                    .tabItem { Label("Профиль", systemImage: "person.crop.circle.fill") }
            }
            .environmentObject(store)
            .tint(.orange)
            .preferredColorScheme(.dark)
        }
    }
}

let screenColor = Color(red: 0.09, green: 0.09, blue: 0.11)
let card = Color(red: 0.14, green: 0.14, blue: 0.17)

extension View {
    func darkList() -> some View {
        scrollContentBackground(.hidden).background(screenColor)
    }
}

// MARK: - Keychain

enum Secret {
    static func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "MiniCode",
         kSecAttrAccount as String: key]
    }
    static func get(_ key: String) -> String {
        var q = query(key)
        q[kSecReturnData as String] = true
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
    static func set(_ key: String, _ value: String) {
        SecItemDelete(query(key) as CFDictionary)
        if value.isEmpty { return }
        var q = query(key)
        q[kSecValueData as String] = Data(value.utf8)
        SecItemAdd(q as CFDictionary, nil)
    }
}

// MARK: - Network

struct AppError: LocalizedError {
    let text: String
    var errorDescription: String? { text }
}

func request(_ url: String, method: String = "GET", token: String = "", body: [String: Any]? = nil) async throws -> Any {
    guard let u = URL(string: url), u.scheme == "https" else { throw AppError(text: "Неверный адрес") }
    var r = URLRequest(url: u)
    r.httpMethod = method
    r.cachePolicy = .reloadIgnoringLocalCacheData
    r.timeoutInterval = 300
    r.setValue("application/json", forHTTPHeaderField: "Accept")
    if !token.isEmpty { r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
    if let body {
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try JSONSerialization.data(withJSONObject: body)
    }
    let (data, response) = try await URLSession.shared.data(for: r)
    let code = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard (200..<300).contains(code) else {
        throw AppError(text: "Ошибка \(code): " + String(decoding: data.prefix(300), as: UTF8.self))
    }
    if data.isEmpty { return [String: Any]() }
    return try JSONSerialization.jsonObject(with: data)
}

func dict(_ value: Any?) -> [String: Any] { value as? [String: Any] ?? [:] }
func list(_ value: Any?) -> [[String: Any]] { value as? [[String: Any]] ?? [] }
func str(_ value: Any?) -> String { value as? String ?? "" }
func num(_ value: Any?) -> Int { value as? Int ?? 0 }

func encode(_ s: String) -> String {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._~/")
    return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
}

// Не отправляем токен GitHub на сторонний сервер при переадресации
final class NoAuthRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        var next = request
        next.setValue(nil, forHTTPHeaderField: "Authorization")
        completionHandler(next)
    }
}

// MARK: - Store

struct Node: Identifiable {
    let path: String
    let isFolder: Bool
    var id: String { path }
    var name: String { (path as NSString).lastPathComponent }
    var depth: Int { path.components(separatedBy: "/").count - 1 }
}

@MainActor
final class Store: ObservableObject {
    @Published var token = Secret.get("github")
    @Published var login = UserDefaults.standard.string(forKey: "login") ?? ""
    @Published var repo = UserDefaults.standard.string(forKey: "repo") ?? "" {
        didSet { UserDefaults.standard.set(repo, forKey: "repo") }
    }
    @Published var branch = UserDefaults.standard.string(forKey: "branch") ?? "main" {
        didSet { UserDefaults.standard.set(branch, forKey: "branch") }
    }
    @Published var files: [Node] = []
    @Published var message = ""

    func signIn(_ newToken: String) async throws {
        let user = dict(try await request("https://api.github.com/user", token: newToken))
        token = newToken
        login = str(user["login"])
        Secret.set("github", newToken)
        UserDefaults.standard.set(login, forKey: "login")
    }

    func signOut() {
        token = ""
        login = ""
        repo = ""
        files = []
        Secret.set("github", "")
        UserDefaults.standard.removeObject(forKey: "login")
    }

    func api(_ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> Any {
        if token.isEmpty { throw AppError(text: "Войдите в GitHub во вкладке «Профиль»") }
        return try await request("https://api.github.com/" + path, method: method, token: token, body: body)
    }

    func repoApi(_ tail: String, method: String = "GET", body: [String: Any]? = nil) async throws -> Any {
        if repo.isEmpty { throw AppError(text: "Выберите репозиторий") }
        return try await api("repos/\(repo)/\(tail)", method: method, body: body)
    }

    func loadTree() async {
        if token.isEmpty || repo.isEmpty { files = []; return }
        do {
            let json = dict(try await repoApi("git/trees/\(encode(branch))?recursive=1"))
            files = list(json["tree"]).map { Node(path: str($0["path"]), isFolder: str($0["type"]) == "tree") }
            message = ""
        } catch {
            files = []
            message = error.localizedDescription
        }
    }

    func read(_ path: String) async throws -> (text: String, sha: String) {
        let json = dict(try await repoApi("contents/\(encode(path))?ref=\(encode(branch))"))
        guard let raw = Data(base64Encoded: str(json["content"]), options: .ignoreUnknownCharacters),
              let text = String(data: raw, encoding: .utf8) else {
            throw AppError(text: "Это не текстовый файл или он слишком большой")
        }
        return (text, str(json["sha"]))
    }

    @discardableResult
    func write(_ path: String, text: String, sha: String?) async throws -> String {
        var body: [String: Any] = [
            "message": "MiniCode: \(path)",
            "content": Data(text.utf8).base64EncodedString(),
            "branch": branch
        ]
        if let sha { body["sha"] = sha }
        let json = dict(try await repoApi("contents/\(encode(path))", method: "PUT", body: body))
        return str(dict(json["content"])["sha"])
    }

    // Создаёт файл или заменяет существующий
    func upsert(_ path: String, text: String) async throws {
        var sha: String?
        do {
            let json = dict(try await repoApi("contents/\(encode(path))?ref=\(encode(branch))"))
            sha = json["sha"] as? String
        } catch let error as AppError where error.text.hasPrefix("Ошибка 404") {
            sha = nil
        }
        try await write(path, text: text, sha: sha)
    }
}

// MARK: - Project

struct SheetKind: Identifiable {
    let id: String
}

struct ProjectView: View {
    @EnvironmentObject var store: Store
    @State private var open: Set<String> = []
    @State private var search = ""
    @State private var sheet: SheetKind?

    var visible: [Node] {
        if !search.isEmpty {
            return store.files.filter { !$0.isFolder && $0.path.localizedCaseInsensitiveContains(search) }
        }
        return store.files.filter { isShown($0) }
    }

    func isShown(_ node: Node) -> Bool {
        var parent = (node.path as NSString).deletingLastPathComponent
        while !parent.isEmpty {
            if !open.contains(parent) { return false }
            parent = (parent as NSString).deletingLastPathComponent
        }
        return true
    }

    var body: some View {
        List {
            Section {
                NavigationLink { ReposView() } label: {
                    Label(store.repo.isEmpty ? "Выбрать репозиторий" : store.repo, systemImage: "shippingbox.fill")
                }
                if !store.repo.isEmpty {
                    NavigationLink { BranchesView() } label: {
                        Label(store.branch, systemImage: "arrow.triangle.branch")
                    }
                }
            }
            .listRowBackground(card)

            if !store.message.isEmpty {
                Text(store.message).foregroundColor(.red).listRowBackground(card)
            }

            Section("Файлы") {
                ForEach(visible) { node in
                    row(node).listRowBackground(card)
                }
            }
        }
        .darkList()
        .searchable(text: $search, prompt: "Поиск файлов")
        .navigationTitle("MiniCode")
        .toolbar {
            Menu {
                Button("Новый файл") { sheet = SheetKind(id: "file") }
                Button("Новый проект iOS") { sheet = SheetKind(id: "ios") }
                Button("Новый HTML-сайт") { sheet = SheetKind(id: "web") }
            } label: {
                Image(systemName: "plus.circle.fill")
            }
        }
        .sheet(item: $sheet) { CreateView(kind: $0.id) }
        .refreshable { await store.loadTree() }
        .task(id: store.repo + "#" + store.branch) { await store.loadTree() }
    }

    @ViewBuilder
    func row(_ node: Node) -> some View {
        if node.isFolder {
            Button {
                if open.contains(node.path) { open.remove(node.path) } else { open.insert(node.path) }
            } label: {
                HStack {
                    Image(systemName: open.contains(node.path) ? "chevron.down" : "chevron.right").frame(width: 16)
                    Image(systemName: "folder.fill").foregroundColor(.blue)
                    Text(node.name).foregroundColor(.primary)
                }
                .padding(.leading, CGFloat(node.depth * 16))
            }
        } else {
            NavigationLink { EditorView(path: node.path) } label: {
                HStack {
                    Image(systemName: node.name.hasSuffix(".swift") ? "swift" : "doc.text").foregroundColor(.orange)
                    Text(node.name)
                }
                .padding(.leading, CGFloat(node.depth * 16))
            }
        }
    }
}

// MARK: - Templates

let iosApp = """
import SwiftUI

@main
struct MyApp: App {
    var body: some Scene {
        WindowGroup {
            Text("Привет!").font(.largeTitle)
        }
    }
}
"""

let iosBuild = """
name: Build IPA
on: workflow_dispatch

permissions:
  contents: read

jobs:
  build:
    runs-on: macos-latest
    steps:
      - uses: actions/checkout@v7
      - run: |
          A=Payload/MyApp.app
          mkdir -p $A
          xcrun -sdk iphoneos swiftc -parse-as-library -target arm64-apple-ios16.0 *.swift -o $A/MyApp
          P=$A/Info.plist
          plutil -create xml1 $P
          plutil -insert CFBundleExecutable -string MyApp $P
          plutil -insert CFBundleIdentifier -string com.example.myapp $P
          plutil -insert CFBundleName -string MyApp $P
          plutil -insert CFBundlePackageType -string APPL $P
          plutil -insert CFBundleShortVersionString -string 1.0 $P
          plutil -insert CFBundleVersion -string 1 $P
          plutil -insert MinimumOSVersion -string 16.0 $P
          plutil -insert UILaunchScreen -xml '<dict/>' $P
          zip -r MyApp.ipa Payload
      - uses: actions/upload-artifact@v6
        with:
          name: IPA
          path: MyApp.ipa
"""

let webPage = """
<!doctype html>
<html lang="ru">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Мой сайт</title>
</head>
<body>
  <h1>Привет!</h1>
</body>
</html>
"""

struct CreateView: View {
    let kind: String
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var message = ""
    @State private var busy = false
    @State private var isPrivate = false

    var body: some View {
        NavigationStack {
            Form {
                TextField(kind == "file" ? "Путь, например Folder/File.swift" : "Имя латиницей, например my-app", text: $name)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                if kind != "file" {
                    Toggle("Приватный репозиторий", isOn: $isPrivate)
                }
                Button("Создать") { Task { await create() } }.disabled(name.isEmpty || busy)
                if busy { ProgressView() }
                if !message.isEmpty { Text(message).foregroundColor(.red) }
            }
            .navigationTitle("Создать")
            .toolbar { Button("Закрыть") { dismiss() } }
        }
    }

    func create() async {
        busy = true
        defer { busy = false }
        do {
            if kind == "file" {
                try await store.write(name, text: "", sha: nil)
            } else {
                let json = dict(try await store.api("user/repos", method: "POST",
                    body: ["name": name, "auto_init": true, "private": isPrivate]))
                store.branch = str(json["default_branch"])
                store.repo = str(json["full_name"])
                try await Task.sleep(nanoseconds: 2_000_000_000)
                if kind == "ios" {
                    try await store.upsert("App.swift", text: iosApp)
                    try await store.upsert(".github/workflows/build.yml", text: iosBuild)
                } else {
                    try await store.upsert("index.html", text: webPage)
                }
            }
            await store.loadTree()
            dismiss()
        } catch {
            message = error.localizedDescription
        }
    }
}

// MARK: - Repositories and branches

struct ReposView: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) private var dismiss
    @State private var repos: [(name: String, branch: String)] = []
    @State private var message = ""

    var body: some View {
        List {
            if !message.isEmpty { Text(message).foregroundColor(.red) }
            ForEach(repos, id: \.name) { item in
                Button(item.name) {
                    store.branch = item.branch
                    store.repo = item.name
                    dismiss()
                }
            }
        }
        .darkList()
        .navigationTitle("Репозитории")
        .task {
            do {
                let json = list(try await store.api("user/repos?per_page=100&sort=updated"))
                repos = json.map { (name: str($0["full_name"]), branch: str($0["default_branch"])) }
            } catch {
                message = error.localizedDescription
            }
        }
    }
}

struct BranchesView: View {
    @EnvironmentObject var store: Store
    @State private var branches: [String] = []
    @State private var newName = ""
    @State private var title = ""
    @State private var main = ""
    @State private var message = ""

    var body: some View {
        List {
            if !message.isEmpty { Text(message) }
            Section("Ветки") {
                ForEach(branches, id: \.self) { name in
                    Button {
                        store.branch = name
                    } label: {
                        HStack {
                            Text(name)
                            Spacer()
                            if name == store.branch { Image(systemName: "checkmark") }
                        }
                    }
                }
            }
            Section("Новая ветка из \(store.branch)") {
                TextField("имя-ветки", text: $newName)
                Button("Создать ветку") { Task { await createBranch() } }.disabled(newName.isEmpty)
            }
            if store.branch != main && !main.isEmpty {
                Section("Pull Request: \(store.branch) → \(main)") {
                    TextField("Название", text: $title)
                    Button("Создать Pull Request") { Task { await createPull() } }.disabled(title.isEmpty)
                }
            }
        }
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        .darkList()
        .navigationTitle("Ветки и PR")
        .task { await load() }
    }

    func load() async {
        do {
            main = str(dict(try await store.api("repos/\(store.repo)"))["default_branch"])
            branches = list(try await store.repoApi("branches?per_page=100")).map { str($0["name"]) }
        } catch {
            message = error.localizedDescription
        }
    }

    func createBranch() async {
        do {
            let ref = dict(try await store.repoApi("git/ref/heads/\(encode(store.branch))"))
            let sha = str(dict(ref["object"])["sha"])
            _ = try await store.repoApi("git/refs", method: "POST", body: ["ref": "refs/heads/\(newName)", "sha": sha])
            store.branch = newName
            newName = ""
            message = "Ветка создана ✅"
            await load()
        } catch {
            message = error.localizedDescription
        }
    }

    func createPull() async {
        do {
            let pr = dict(try await store.repoApi("pulls", method: "POST",
                body: ["title": title, "head": store.branch, "base": main]))
            message = "Pull Request #\(num(pr["number"])) создан ✅"
            title = ""
        } catch {
            message = error.localizedDescription
        }
    }
}

// MARK: - Editor

struct CodeText: UIViewRepresentable {
    @Binding var text: String

    func makeUIView(context: Context) -> UITextView {
        let v = UITextView()
        v.backgroundColor = UIColor(red: 0.09, green: 0.09, blue: 0.11, alpha: 1)
        v.autocorrectionType = .no
        v.autocapitalizationType = .none
        v.smartQuotesType = .no
        v.smartDashesType = .no
        v.smartInsertDeleteType = .no
        v.keyboardDismissMode = .interactive
        v.delegate = context.coordinator
        return v
    }

    func updateUIView(_ v: UITextView, context: Context) {
        context.coordinator.parent = self
        if v.text != text || v.textStorage.length == 0 {
            v.text = text
            highlight(v)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func highlight(_ v: UITextView) {
        let font = UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let base: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor.white]
        v.typingAttributes = base
        let all = NSRange(location: 0, length: v.textStorage.length)
        v.textStorage.setAttributes(base, range: all)
        if all.length > 60_000 { return }
        let rules: [(String, UIColor)] = [
            ("\\b(import|struct|class|enum|func|var|let|if|else|for|while|return|guard|switch|case|try|await|async|throws|private|static|some|self|true|false|nil|const|function)\\b", .systemPink),
            ("\\b[A-Z][A-Za-z0-9_]*\\b", .systemTeal),
            ("\\b[0-9]+\\b", .systemYellow),
            ("\"[^\"\\n]*\"", .systemOrange),
            ("(?<!:)//.*", .systemGray)
        ]
        for (pattern, color) in rules {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            for match in regex.matches(in: v.text, range: all) {
                v.textStorage.addAttribute(.foregroundColor, value: color, range: match.range)
            }
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: CodeText
        init(_ parent: CodeText) { self.parent = parent }
        func textViewDidChange(_ v: UITextView) {
            if v.markedTextRange == nil { parent.highlight(v) }
            parent.text = v.text
        }
    }
}

struct EditorView: View {
    let path: String
    @EnvironmentObject var store: Store
    @State private var text = ""
    @State private var saved = ""
    @State private var sha = ""
    @State private var message = ""
    @State private var busy = false

    var body: some View {
        VStack(spacing: 4) {
            if busy { ProgressView() }
            if !message.isEmpty { Text(message).font(.footnote).padding(.horizontal) }
            CodeText(text: $text)
            HStack {
                Text(store.branch)
                Spacer()
                Text("\(text.components(separatedBy: "\n").count) строк")
            }
            .font(.caption.monospaced())
            .foregroundColor(.secondary)
            .padding(.horizontal)
        }
        .background(screenColor)
        .navigationTitle((path as NSString).lastPathComponent)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Button("Сохранить") { Task { await save() } }
                .disabled(sha.isEmpty || busy || text == saved)
        }
        .task { if sha.isEmpty { await load() } }
    }

    func load() async {
        busy = true
        defer { busy = false }
        do {
            let file = try await store.read(path)
            text = file.text
            saved = file.text
            sha = file.sha
        } catch {
            message = error.localizedDescription
        }
    }

    func save() async {
        busy = true
        defer { busy = false }
        do {
            let snapshot = text
            sha = try await store.write(path, text: snapshot, sha: sha)
            saved = snapshot
            message = "Отправлено в GitHub ✅"
        } catch {
            message = error.localizedDescription
        }
    }
}

// MARK: - AI chat

struct Bubble: Identifiable {
    let id = UUID()
    let mine: Bool
    let text: String
}

struct Change: Identifiable {
    var id: String { repo + "#" + branch + "#" + path }
    let repo: String
    let branch: String
    let path: String
    let text: String
}

func tool(_ name: String, _ info: String, _ fields: [String]) -> [String: Any] {
    var props: [String: Any] = [:]
    for field in fields { props[field] = ["type": "string"] }
    let params: [String: Any] = ["type": "object", "properties": props, "required": fields]
    return ["type": "function", "function": ["name": name, "description": info, "parameters": params] as [String: Any]]
}

struct ChatView: View {
    @EnvironmentObject var store: Store
    @State private var bubbles: [Bubble] = []
    @State private var history: [[String: Any]] = []
    @State private var changes: [Change] = []
    @State private var input = ""
    @State private var busy = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 10) {
                    if bubbles.isEmpty {
                        Text("Спросите про проект: «что делает App.swift?» или «добавь кнопку»")
                            .foregroundColor(.secondary).padding(.top, 40)
                    }
                    ForEach(bubbles) { bubbleView($0) }
                    ForEach(changes) { changeView($0) }
                    if busy { ProgressView() }
                }
                .padding()
            }
            .scrollDismissesKeyboard(.interactively)
            HStack {
                TextField("Сообщение", text: $input, axis: .vertical)
                    .lineLimit(1...5)
                    .padding(10)
                    .background(card)
                    .cornerRadius(18)
                Button { Task { await send() } } label: {
                    Image(systemName: "arrow.up.circle.fill").font(.title)
                }
                .disabled(input.isEmpty || busy)
            }
            .padding(8)
        }
        .background(screenColor)
        .navigationTitle("ИИ чат")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Button("Очистить") { bubbles = []; history = []; changes = [] }.disabled(busy)
        }
        .onChange(of: store.repo) { _ in bubbles = []; history = []; changes = [] }
    }

    func bubbleView(_ b: Bubble) -> some View {
        HStack {
            if b.mine { Spacer(minLength: 40) }
            Text(b.text)
                .textSelection(.enabled)
                .padding(10)
                .background(b.mine ? Color.orange.opacity(0.35) : card)
                .cornerRadius(14)
            if !b.mine { Spacer(minLength: 40) }
        }
    }

    func changeView(_ c: Change) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(c.path, systemImage: "pencil.circle.fill").font(.headline)
            DisclosureGroup("Показать новый код") {
                Text(c.text).font(.system(size: 11, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Button("Применить") { Task { await apply(c) } }.buttonStyle(.borderedProminent)
                Button("Отклонить") { changes.removeAll { $0.id == c.id } }.buttonStyle(.bordered)
            }
        }
        .padding()
        .background(card)
        .cornerRadius(14)
    }

    func apply(_ c: Change) async {
        if c.repo != store.repo || c.branch != store.branch {
            bubbles.append(Bubble(mine: false, text: "Сначала вернитесь в \(c.repo), ветка \(c.branch)"))
            return
        }
        do {
            try await store.upsert(c.path, text: c.text)
            changes.removeAll { $0.id == c.id }
            bubbles.append(Bubble(mine: false, text: "✅ \(c.path) отправлен в GitHub"))
            await store.loadTree()
        } catch {
            bubbles.append(Bubble(mine: false, text: error.localizedDescription))
        }
    }

    func run(_ name: String, _ args: [String: Any]) async -> String {
        do {
            switch name {
            case "list_files":
                return store.files.filter { !$0.isFolder }.map { $0.path }.joined(separator: "\n")
            case "read_file":
                let path = str(args["path"])
                if let c = changes.first(where: { $0.path == path && $0.repo == store.repo && $0.branch == store.branch }) {
                    return c.text
                }
                return String(try await store.read(path).text.prefix(100_000))
            case "write_file":
                let c = Change(repo: store.repo, branch: store.branch, path: str(args["path"]), text: str(args["content"]))
                changes.removeAll { $0.id == c.id }
                changes.append(c)
                return "Proposed. The user must press Apply before it is saved."
            default:
                return "Unknown tool"
            }
        } catch {
            return error.localizedDescription
        }
    }

    func send() async {
        let question = input
        input = ""
        bubbles.append(Bubble(mine: true, text: question))
        busy = true
        defer { busy = false }
        do {
            let key = Secret.get("ai")
            let model = UserDefaults.standard.string(forKey: "model") ?? ""
            var base = UserDefaults.standard.string(forKey: "url") ?? "https://api.openai.com/v1"
            while base.hasSuffix("/") { base.removeLast() }
            if key.isEmpty || model.isEmpty { throw AppError(text: "Добавьте API-ключ ИИ и модель в «Профиле»") }
            if store.repo.isEmpty { throw AppError(text: "Сначала выберите репозиторий") }
            if store.files.isEmpty { await store.loadTree() }

            let system = "You are a coding assistant inside an iPhone app. Repository: \(store.repo), branch: \(store.branch). Use the tools to inspect files before answering. To change a file, call write_file with the complete new content. Reply in the user's language."
            var messages = history
            if messages.isEmpty { messages.append(["role": "system", "content": system]) }
            messages.append(["role": "user", "content": question])
            let tools = [
                tool("list_files", "List all files in the repository", []),
                tool("read_file", "Read a text file", ["path"]),
                tool("write_file", "Propose new full content of a file", ["path", "content"])
            ]

            for _ in 0..<10 {
                let json = dict(try await request(base + "/chat/completions", method: "POST", token: key,
                    body: ["model": model, "messages": messages, "tools": tools]))
                let choice = list(json["choices"]).first ?? [:]
                if str(choice["finish_reason"]) == "length" { throw AppError(text: "Ответ ИИ обрезан, файл слишком большой") }
                let answer = dict(choice["message"])
                let calls = list(answer["tool_calls"])
                var entry: [String: Any] = ["role": "assistant", "content": str(answer["content"])]
                if !calls.isEmpty { entry["tool_calls"] = calls }
                messages.append(entry)
                if calls.isEmpty {
                    history = messages
                    bubbles.append(Bubble(mine: false, text: str(answer["content"])))
                    return
                }
                for call in calls {
                    let function = dict(call["function"])
                    let raw = Data(str(function["arguments"]).utf8)
                    let args = dict(try? JSONSerialization.jsonObject(with: raw))
                    let result = await run(str(function["name"]), args)
                    messages.append(["role": "tool", "tool_call_id": str(call["id"]), "content": result])
                }
            }
            throw AppError(text: "Слишком много шагов, уточните задачу")
        } catch {
            bubbles.append(Bubble(mine: false, text: error.localizedDescription))
        }
    }
}

// MARK: - Run

struct BuildRun: Identifiable {
    let id: Int
    let title: String
    let status: String
    let result: String
    let url: String
    var icon: String {
        if status != "completed" { return "🟡" }
        return result == "success" ? "✅" : "❌"
    }
}

struct BuildView: View {
    @EnvironmentObject var store: Store
    @State private var workflows: [(id: Int, name: String)] = []
    @State private var selected = 0
    @State private var runs: [BuildRun] = []
    @State private var message = ""
    @State private var busy = false
    @State private var downloaded: URL?

    var body: some View {
        List {
            Section {
                if workflows.isEmpty {
                    Text("В репозитории нет файлов сборки").foregroundColor(.secondary)
                } else {
                    Picker("Сборка", selection: $selected) {
                        ForEach(workflows, id: \.id) { Text($0.name).tag($0.id) }
                    }
                    Button { Task { await start() } } label: {
                        Label("Run", systemImage: "play.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                }
            }
            .listRowBackground(card)

            if !message.isEmpty { Text(message).listRowBackground(card) }
            if busy { ProgressView().listRowBackground(card) }
            if let file = downloaded {
                ShareLink(item: file) { Label("Сохранить IPA (zip) в «Файлы»", systemImage: "square.and.arrow.down") }
                    .listRowBackground(card)
            }

            Section("Запуски") {
                ForEach(runs) { runRow($0).listRowBackground(card) }
            }
        }
        .darkList()
        .navigationTitle("Run")
        .refreshable { await load() }
        .task(id: store.repo) { downloaded = nil; await load() }
    }

    func runRow(_ run: BuildRun) -> some View {
        HStack {
            Text("\(run.icon) \(run.title)")
            Spacer()
            if run.result == "success" {
                Button("IPA") { Task { await download(run) } }.buttonStyle(.bordered).disabled(busy)
            }
            if let url = URL(string: run.url) {
                Link(destination: url) { Image(systemName: "info.circle") }.buttonStyle(.borderless)
            }
        }
    }

    func load() async {
        do {
            let flows = list(dict(try await store.repoApi("actions/workflows"))["workflows"])
            workflows = flows.map { (id: num($0["id"]), name: str($0["name"])) }
            if !workflows.contains(where: { $0.id == selected }) { selected = workflows.first?.id ?? 0 }
            let items = list(dict(try await store.repoApi("actions/runs?per_page=10"))["workflow_runs"])
            runs = items.map {
                BuildRun(id: num($0["id"]), title: "\(str($0["name"])) #\(num($0["run_number"]))",
                         status: str($0["status"]), result: str($0["conclusion"]), url: str($0["html_url"]))
            }
            message = ""
        } catch {
            workflows = []
            runs = []
            message = error.localizedDescription
        }
    }

    func start() async {
        do {
            _ = try await store.repoApi("actions/workflows/\(selected)/dispatches", method: "POST", body: ["ref": store.branch])
            message = "Запущено ✅"
            for _ in 0..<40 {
                try await Task.sleep(nanoseconds: 10_000_000_000)
                await load()
                if runs.first?.status == "completed" { return }
                message = "Идёт сборка…"
            }
        } catch {
            message = error.localizedDescription
        }
    }

    func download(_ run: BuildRun) async {
        busy = true
        defer { busy = false }
        do {
            let json = dict(try await store.repoApi("actions/runs/\(run.id)/artifacts"))
            guard let item = list(json["artifacts"]).first,
                  let url = URL(string: str(item["archive_download_url"])) else {
                throw AppError(text: "У этой сборки нет файлов")
            }
            var r = URLRequest(url: url)
            r.setValue("Bearer \(store.token)", forHTTPHeaderField: "Authorization")
            let (temp, response) = try await URLSession.shared.download(for: r, delegate: NoAuthRedirect())
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if code != 200 { throw AppError(text: "Не удалось скачать: \(code)") }
            let target = FileManager.default.temporaryDirectory.appendingPathComponent("IPA-\(run.id).zip")
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: temp, to: target)
            downloaded = target
            message = "Скачано ✅"
        } catch {
            message = error.localizedDescription
        }
    }
}

// MARK: - Profile

struct ProfileView: View {
    @EnvironmentObject var store: Store
    @AppStorage("clientID") private var clientID = ""
    @AppStorage("url") private var url = "https://api.openai.com/v1"
    @AppStorage("model") private var model = ""
    @State private var key = Secret.get("ai")
    @State private var code = ""
    @State private var message = ""
    @State private var models: [String] = []
    @State private var waiting = false

    var body: some View {
        Form {
            Section("GitHub") {
                if store.token.isEmpty {
                    githubLogin
                } else {
                    Label(store.login.isEmpty ? "Подключён" : store.login, systemImage: "checkmark.seal.fill")
                    Button("Выйти", role: .destructive) { store.signOut() }
                }
            }
            Section("ИИ") {
                TextField("Адрес API", text: $url)
                SecureField("API-ключ", text: $key)
                    .onChange(of: key) { Secret.set("ai", $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
                TextField("Модель", text: $model)
                Button("Показать список моделей") { Task { await loadModels() } }
                ForEach(models, id: \.self) { name in
                    Button(name) { model = name; models = [] }
                }
            }
            if !message.isEmpty { Text(message) }
        }
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        .darkList()
        .navigationTitle("Профиль")
    }

    @ViewBuilder
    var githubLogin: some View {
        TextField("Client ID (вводится один раз)", text: $clientID)
        Button("Войти через GitHub") { Task { await login() } }
            .disabled(clientID.isEmpty || waiting)
        if !code.isEmpty {
            Text(code).font(.largeTitle.monospaced().bold()).textSelection(.enabled)
            Button("Скопировать код и открыть GitHub") {
                UIPasteboard.general.string = code
                if let page = URL(string: "https://github.com/login/device") { UIApplication.shared.open(page) }
            }
        }
    }

    func login() async {
        waiting = true
        defer { waiting = false; code = "" }
        do {
            let id = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
            let start = dict(try await request("https://github.com/login/device/code", method: "POST",
                body: ["client_id": id, "scope": "repo workflow"]))
            code = str(start["user_code"])
            if code.isEmpty { throw AppError(text: "Проверьте Client ID и галочку Device Flow") }
            message = "Введите этот код на GitHub и вернитесь сюда"
            var wait = max(num(start["interval"]), 5)
            let end = Date().addingTimeInterval(TimeInterval(num(start["expires_in"])))
            while Date() < end {
                try await Task.sleep(nanoseconds: UInt64(wait) * 1_000_000_000)
                let body: [String: Any] = ["client_id": id,
                    "device_code": str(start["device_code"]),
                    "grant_type": "urn:ietf:params:oauth:grant-type:device_code"]
                guard let answer = try? await request("https://github.com/login/oauth/access_token", method: "POST", body: body) else { continue }
                let json = dict(answer)
                let token = str(json["access_token"])
                if !token.isEmpty {
                    try await store.signIn(token)
                    message = "GitHub подключён ✅"
                    return
                }
                let error = str(json["error"])
                if error == "slow_down" { wait += 5 }
                else if error != "authorization_pending" { throw AppError(text: "Вход отменён: \(error)") }
            }
            message = "Код устарел, попробуйте снова"
        } catch {
            message = error.localizedDescription
        }
    }

    func loadModels() async {
        do {
            var base = url
            while base.hasSuffix("/") { base.removeLast() }
            let json = dict(try await request(base + "/models", token: Secret.get("ai")))
            models = list(json["data"]).map { str($0["id"]) }.sorted()
            message = ""
        } catch {
            message = error.localizedDescription
        }
    }
}
