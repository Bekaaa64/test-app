import SwiftUI
import UIKit
import Security

@main
struct MiniCodeApp: App {
    var body: some Scene {
        WindowGroup {
            TabView {
                NavigationStack { FolderView(path: "") }
                    .tabItem { Label("Код", systemImage: "doc.text") }
                NavigationStack { BuildView() }
                    .tabItem { Label("Сборка", systemImage: "hammer") }
                NavigationStack { SettingsView() }
                    .tabItem { Label("Настройки", systemImage: "gear") }
            }
        }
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
        var q = query(key)
        q[kSecValueData as String] = Data(value.utf8)
        SecItemAdd(q as CFDictionary, nil)
    }
}

func setting(_ key: String, _ fallback: String) -> String {
    let v = (UserDefaults.standard.string(forKey: key) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    return v.isEmpty ? fallback : v
}

// MARK: - Network

struct AppError: LocalizedError {
    let text: String
    var errorDescription: String? { text }
}

func send(_ url: String, method: String = "GET", token: String, body: [String: Any]? = nil) async throws -> Data {
    guard let u = URL(string: url), u.scheme == "https" else { throw AppError(text: "Неверный адрес (нужен https)") }
    var r = URLRequest(url: u)
    r.httpMethod = method
    r.cachePolicy = .reloadIgnoringLocalCacheData
    r.timeoutInterval = 300
    r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    if let body {
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try JSONSerialization.data(withJSONObject: body)
    }
    let (data, response) = try await URLSession.shared.data(for: r)
    let code = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard (200..<300).contains(code) else {
        throw AppError(text: "Ошибка \(code): " + String(decoding: data.prefix(400), as: UTF8.self))
    }
    return data
}

func github(_ tail: String, method: String = "GET", body: [String: Any]? = nil) async throws -> Data {
    let repo = setting("repo", "")
    let token = Secret.get("github")
    if repo.isEmpty || token.isEmpty { throw AppError(text: "Заполните репозиторий и токен в настройках") }
    return try await send("https://api.github.com/repos/\(repo)/\(tail)", method: method, token: token, body: body)
}

func contentsPath(_ path: String) -> String {
    "contents/" + (path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path)
}

// MARK: - Files

struct Item: Decodable, Identifiable {
    let name: String
    let path: String
    let type: String
    var id: String { path }
}

struct FileData: Decodable {
    let content: String
    let sha: String
}

struct FolderView: View {
    let path: String
    @State private var items: [Item] = []
    @State private var message = ""

    var body: some View {
        List {
            if !message.isEmpty { Text(message).foregroundColor(.red) }
            ForEach(items) { item in
                NavigationLink {
                    if item.type == "dir" {
                        FolderView(path: item.path)
                    } else {
                        EditorView(path: item.path)
                    }
                } label: {
                    Label(item.name, systemImage: item.type == "dir" ? "folder" : "doc")
                }
            }
        }
        .navigationTitle(path.isEmpty ? "Файлы" : path)
        .refreshable { await load() }
        .task { await load() }
    }

    func load() async {
        do {
            let data = try await github(contentsPath(path))
            items = try JSONDecoder().decode([Item].self, from: data)
            message = ""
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
        v.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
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
        if v.text != text { v.text = text }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: CodeText
        init(_ parent: CodeText) { self.parent = parent }
        func textViewDidChange(_ v: UITextView) { parent.text = v.text }
    }
}

struct EditorView: View {
    let path: String
    @State private var text = ""
    @State private var sha = ""
    @State private var message = ""
    @State private var busy = false
    @State private var showAI = false

    var body: some View {
        VStack(spacing: 4) {
            if busy { ProgressView() }
            if !message.isEmpty { Text(message).font(.footnote).padding(.horizontal) }
            CodeText(text: $text)
        }
        .navigationTitle((path as NSString).lastPathComponent)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Button("ИИ") { showAI = true }.disabled(sha.isEmpty || busy)
            Button("Сохранить") { Task { await save() } }.disabled(sha.isEmpty || busy)
        }
        .sheet(isPresented: $showAI) { AIView(path: path, text: $text) }
        .task { if sha.isEmpty { await load() } }
    }

    func load() async {
        busy = true
        defer { busy = false }
        do {
            let data = try await github(contentsPath(path))
            let file = try JSONDecoder().decode(FileData.self, from: data)
            guard let raw = Data(base64Encoded: file.content, options: .ignoreUnknownCharacters),
                  let decoded = String(data: raw, encoding: .utf8) else {
                message = "Это не текстовый файл"
                return
            }
            text = decoded
            sha = file.sha
        } catch {
            message = error.localizedDescription
        }
    }

    func save() async {
        busy = true
        defer { busy = false }
        do {
            let data = try await github(contentsPath(path), method: "PUT", body: [
                "message": "Изменён \(path) из MiniCode",
                "content": Data(text.utf8).base64EncodedString(),
                "sha": sha
            ])
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            if let new = (json?["content"] as? [String: Any])?["sha"] as? String { sha = new }
            message = "Сохранено ✅"
        } catch {
            message = error.localizedDescription
        }
    }
}

// MARK: - AI

struct AIView: View {
    let path: String
    @Binding var text: String
    @Environment(\.dismiss) private var dismiss
    @State private var task = ""
    @State private var result = ""
    @State private var message = ""
    @State private var busy = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Что сделать") {
                    TextField("Например: исправь ошибку ...", text: $task, axis: .vertical)
                    Button("Отправить") { Task { await ask() } }.disabled(task.isEmpty || busy)
                    if busy { ProgressView() }
                    if !message.isEmpty { Text(message).foregroundColor(.red) }
                }
                if !result.isEmpty {
                    Section("Предложение ИИ (проверьте)") {
                        Text(result).font(.system(size: 12, design: .monospaced))
                        Button("Заменить код") {
                            text = result
                            dismiss()
                        }
                    }
                }
            }
            .navigationTitle("ИИ-помощник")
            .toolbar { Button("Закрыть") { dismiss() } }
        }
    }

    func ask() async {
        busy = true
        message = ""
        result = ""
        defer { busy = false }
        do {
            let key = Secret.get("ai")
            let model = setting("model", "")
            if key.isEmpty || model.isEmpty { throw AppError(text: "Укажите API-ключ и модель в настройках") }
            var base = setting("url", "https://api.openai.com/v1")
            while base.hasSuffix("/") { base.removeLast() }
            let data = try await send(base + "/chat/completions", method: "POST", token: key, body: [
                "model": model,
                "messages": [
                    ["role": "system", "content": "You are a code assistant. Return only the complete updated file, without explanations or markdown."],
                    ["role": "user", "content": "File: \(path)\nTask: \(task)\n\n\(text)"]
                ]
            ])
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let choice = (json?["choices"] as? [[String: Any]])?.first
            guard let answer = (choice?["message"] as? [String: Any])?["content"] as? String else {
                throw AppError(text: "Пустой ответ ИИ")
            }
            if choice?["finish_reason"] as? String == "length" {
                throw AppError(text: "Ответ обрезан: файл слишком большой")
            }
            var lines = answer.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n")
            if lines.first?.hasPrefix("```") == true {
                lines.removeFirst()
                if lines.last?.hasPrefix("```") == true { lines.removeLast() }
            }
            result = lines.joined(separator: "\n") + "\n"
        } catch {
            message = error.localizedDescription
        }
    }
}

// MARK: - Build

struct Run: Decodable, Identifiable {
    let id: Int
    let run_number: Int
    let status: String
    let conclusion: String?
    let html_url: String
}

struct Runs: Decodable {
    let workflow_runs: [Run]
}

struct BuildView: View {
    @State private var runs: [Run] = []
    @State private var message = ""

    var body: some View {
        List {
            Button("▶️ Собрать") { Task { await start() } }
            Button("Обновить") { Task { await load() } }
            if !message.isEmpty { Text(message) }
            ForEach(runs) { run in
                if let url = URL(string: run.html_url) {
                    Link("\(icon(run)) Сборка #\(run.run_number)", destination: url)
                }
            }
        }
        .navigationTitle("Сборка")
        .refreshable { await load() }
        .task { await load() }
    }

    func icon(_ run: Run) -> String {
        if run.status != "completed" { return "🟡" }
        return run.conclusion == "success" ? "✅" : "❌"
    }

    var workflow: String { "actions/workflows/\(setting("workflow", "test.yml"))" }

    func load() async {
        do {
            let data = try await github(workflow + "/runs?per_page=10")
            runs = try JSONDecoder().decode(Runs.self, from: data).workflow_runs
        } catch {
            message = error.localizedDescription
        }
    }

    func start() async {
        do {
            _ = try await github(workflow + "/dispatches", method: "POST", body: ["ref": setting("branch", "main")])
            message = "Запущено. Обновите через несколько секунд."
        } catch {
            message = error.localizedDescription
        }
    }
}

// MARK: - Settings

struct SettingsView: View {
    @AppStorage("repo") private var repo = ""
    @AppStorage("branch") private var branch = "main"
    @AppStorage("workflow") private var workflow = "test.yml"
    @AppStorage("url") private var url = "https://api.openai.com/v1"
    @AppStorage("model") private var model = ""
    @State private var token = Secret.get("github")
    @State private var key = Secret.get("ai")
    @State private var message = ""

    var body: some View {
        Form {
            Section("GitHub") {
                TextField("Логин/репозиторий", text: $repo)
                SecureField("Токен GitHub", text: $token)
                TextField("Ветка", text: $branch)
                TextField("Файл сборки", text: $workflow)
            }
            Section("ИИ") {
                TextField("Адрес API", text: $url)
                SecureField("API-ключ", text: $key)
                TextField("Название модели", text: $model)
            }
            Button("Сохранить ключи") {
                Secret.set("github", token.trimmingCharacters(in: .whitespacesAndNewlines))
                Secret.set("ai", key.trimmingCharacters(in: .whitespacesAndNewlines))
                message = "Сохранено ✅"
            }
            if !message.isEmpty { Text(message) }
        }
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        .navigationTitle("Настройки")
    }
}
