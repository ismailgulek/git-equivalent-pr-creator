import AppKit
import SwiftUI

struct GitResult { let status: Int32; let output: String; let error: String }

@MainActor
final class AppModel: ObservableObject {
    @Published var repository = UserDefaults.standard.string(forKey: "repoPath") ?? ""
    @Published var currentBranch = ""
    @Published var targetBranch = UserDefaults.standard.string(forKey: "targetBranch") ?? ""
    @Published var newBranchName = ""
    @Published var localBranches: [String] = []
    @Published var otherBranches: [String] = []
    @Published var showNonLocalCurrent = false
    @Published var showNonLocalTarget = false
    @Published var frequentTargets = UserDefaults.standard.stringArray(forKey: "frequentTargets") ?? []
    @Published var status = "Choose a Git repository to get started."
    @Published var isError = false
    @Published var busy = false
    @Published var createdBranch = ""
    @Published var canPush = false

    var targetBranches: [String] { localBranches + (showNonLocalTarget ? otherBranches : []) }
    var currentBranches: [String] { localBranches + (showNonLocalCurrent ? otherBranches : []) }
    var suggestedName: String { Self.equivalentBranch(currentBranch, targetBranch) }
    var taskIdentifier: String { Self.taskIdentifier(from: currentBranch) }
    var canCreate: Bool { !repository.isEmpty && !currentBranch.isEmpty && !targetBranch.isEmpty && !taskIdentifier.isEmpty && !newBranchName.isEmpty && !targetBranches.contains("refs/heads/\(newBranchName)") && !localBranches.contains("refs/heads/\(newBranchName)") }

    func chooseRepository() {
        let panel = NSOpenPanel()
        panel.title = "Choose Git Repository"
        panel.message = "Select a repository folder."
        panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.canCreateDirectories = false; panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            repository = url.path; UserDefaults.standard.set(repository, forKey: "repoPath"); loadBranches()
        }
    }

    func loadBranches() {
        guard !repository.isEmpty else { return }
        busy = true
        Task {
            defer { busy = false }
            let locals = await runGit(["for-each-ref", "--format=%(refname)", "refs/heads"], at: repository)
            let remotes = await runGit(["for-each-ref", "--format=%(refname)", "refs/remotes"], at: repository)
            guard locals.status == 0, remotes.status == 0 else {
                status = locals.status != 0 ? (locals.error.isEmpty ? "Could not read local branches." : locals.error) : (remotes.error.isEmpty ? "Could not read other branches." : remotes.error)
                isError = true; return
            }
            localBranches = lines(locals.output).sorted()
            otherBranches = lines(remotes.output).filter { !$0.hasSuffix("/HEAD") }.sorted()
            let head = await runGit(["symbolic-ref", "--quiet", "HEAD"], at: repository)
            if head.status == 0 { currentBranch = head.output.trimmingCharacters(in: .whitespacesAndNewlines) }
            if !targetBranches.contains(targetBranch) {
                targetBranch = localBranches.first(where: { display($0) == "develop" }) ?? localBranches.first(where: { display($0) == "main" }) ?? localBranches.first ?? ""
            }
            saveTarget()
            updateSuggestedName()
            status = "Loaded \(localBranches.count) local branches."
            isError = false
        }
    }

    func saveTarget() {
        UserDefaults.standard.set(targetBranch, forKey: "targetBranch")
        guard !targetBranch.isEmpty else { return }
        frequentTargets.removeAll { $0 == targetBranch }
        frequentTargets.insert(targetBranch, at: 0)
        frequentTargets = Array(frequentTargets.prefix(5))
        UserDefaults.standard.set(frequentTargets, forKey: "frequentTargets")
    }

    func updateSuggestedName() {
        newBranchName = Self.equivalentBranch(currentBranch, targetBranch)
    }

    func createBranch() {
        guard !busy, canCreate else { return }
        busy = true; isError = false
        let name = newBranchName.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = targetBranch
        let source = currentBranch
        let taskID = taskIdentifier
        status = "Finding commits starting with \(taskID)…"
        Task {
            defer { busy = false }
            let history = await runGit(["log", "--reverse", "--no-merges", "--format=%H%x00%s%x00", "\(target)..\(source)"], at: repository)
            guard history.status == 0 else {
                status = history.error.isEmpty ? "Could not inspect commits between the selected branches." : history.error
                isError = true; return
            }
            let fields = history.output.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)
            var matchingCommits: [String] = []
            var index = 0
            while index + 1 < fields.count {
                let oid = fields[index].trimmingCharacters(in: .whitespacesAndNewlines)
                let subject = fields[index + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                if subject.hasPrefix(taskID) { matchingCommits.append(oid) }
                index += 2
            }
            guard !matchingCommits.isEmpty else {
                status = "No commits beginning with \(taskID) were found on \(display(source)) that are not already in \(display(target)). No branch was created."
                isError = true; return
            }

            let worktree = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("EquivalentPR-\(UUID().uuidString)").path
            status = "Creating \(name) from \(display(target)) and applying \(matchingCommits.count) matching commit(s)…"
            let created = await runGit(["worktree", "add", "-b", name, worktree, target], at: repository)
            guard created.status == 0 else {
                status = created.error.isEmpty ? "Could not create the branch from \(display(target))." : created.error
                isError = true; return
            }

            for (commitIndex, oid) in matchingCommits.enumerated() {
                let picked = await runGit(["cherry-pick", oid], at: worktree)
                guard picked.status == 0 else {
                    _ = await runGit(["cherry-pick", "--abort"], at: worktree)
                    _ = await runGit(["worktree", "remove", "--force", worktree], at: repository)
                    _ = await runGit(["branch", "-D", name], at: repository)
                    let detail = picked.error.isEmpty ? picked.output : picked.error
                    status = "Cherry-pick \(commitIndex + 1) of \(matchingCommits.count) failed. The partial branch was removed.\n\(detail)"
                    isError = true; return
                }
            }
            let removed = await runGit(["worktree", "remove", "--force", worktree], at: repository)
            createdBranch = name
            canPush = true
            if !localBranches.contains("refs/heads/\(name)") { localBranches.append("refs/heads/\(name)"); localBranches.sort() }
            status = "Created \(name) from \(display(target)) with \(matchingCommits.count) commit(s) starting with \(taskID). The new branch is ready for a PR."
            if removed.status != 0 { status += " The temporary worktree could not be removed: \(removed.error)" }
            isError = false
        }
    }

    func copyBranch() {
        guard !newBranchName.isEmpty else { return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(newBranchName, forType: .string)
        status = "Copied \(newBranchName) to the clipboard."; isError = false
    }

    func pushBranch() {
        guard canPush, !busy else { return }
        busy = true; status = "Pushing \(createdBranch)…"; isError = false
        let name = createdBranch
        Task {
            defer { busy = false }
            let upstream = await runGit(["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}"], at: repository)
            var remote = ""
            if upstream.status == 0 {
                let value = upstream.output.trimmingCharacters(in: .whitespacesAndNewlines)
                remote = String(value.split(separator: "/").first ?? "")
            }
            if remote.isEmpty {
                let base = display(currentBranch)
                let configured = await runGit(["config", "--get", "branch.\(base).remote"], at: repository)
                if configured.status == 0 { remote = configured.output.trimmingCharacters(in: .whitespacesAndNewlines) }
            }
            if remote.isEmpty, currentBranch.hasPrefix("refs/remotes/") {
                remote = remoteName(currentBranch)
            }
            if remote.isEmpty {
                let remotes = await runGit(["remote"], at: repository)
                let names = lines(remotes.output)
                if names.count == 1 { remote = names[0] }
            }
            guard !remote.isEmpty else { status = "No Git remote is configured. Add a remote, then try pushing again."; isError = true; return }
            let result = await runGit(["push", "-u", remote, "refs/heads/\(name):refs/heads/\(name)"], at: repository)
            if result.status == 0 { status = "Pushed \(name) to \(remote)."; canPush = false; isError = false }
            else { status = result.error.isEmpty ? "Push failed." : result.error; isError = true }
        }
    }

    static func equivalentBranch(_ sourceRef: String, _ targetRef: String) -> String {
        let source = display(sourceRef), target = display(targetRef)
        guard !source.isEmpty, !target.isEmpty else { return "" }
        let tokens = target.split(separator: "/").map(String.init)
        // Preserve common target names such as develop/release/hotfix, including compound branch paths.
        let targetTag: String
        if let last = tokens.last?.lowercased(), ["dev", "develop", "rel", "release", "hotfix"].contains(last) { targetTag = ["develop": "dev", "release": "rel"][last] ?? last }
        else { targetTag = tokens.last ?? target }
        let clean = source.replacingOccurrences(of: #"_to_[^/]+$"#, with: "", options: .regularExpression)
        return "\(clean)_to_\(targetTag)"
    }

    static func taskIdentifier(from sourceRef: String) -> String {
        guard let leaf = display(sourceRef).split(separator: "/").last else { return "" }
        let component = String(leaf)
        guard let range = component.range(of: #"[A-Za-z][A-Za-z0-9]*-[0-9]+"#, options: .regularExpression) else { return "" }
        return String(component[range])
    }
}

func display(_ ref: String) -> String {
    if ref.hasPrefix("refs/heads/") { return String(ref.dropFirst("refs/heads/".count)) }
    if ref.hasPrefix("refs/remotes/") { return String(ref.dropFirst("refs/remotes/".count)) }
    return ref
}
func lines(_ text: String) -> [String] { text.split(separator: "\n").map(String.init).filter { !$0.isEmpty } }
func remoteName(_ ref: String) -> String {
    guard ref.hasPrefix("refs/remotes/") else { return "" }
    return String(ref.dropFirst("refs/remotes/".count).split(separator: "/").first ?? "")
}
func runGit(_ args: [String], at directory: String) async -> GitResult {
    await Task.detached(priority: .userInitiated) {
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/env"); process.arguments = ["git"] + args
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        let out = Pipe(), err = Pipe(); process.standardOutput = out; process.standardError = err
        do {
            try process.run(); let stdout = out.fileHandleForReading.readDataToEndOfFile(); let stderr = err.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
            return GitResult(status: process.terminationStatus, output: String(decoding: stdout, as: UTF8.self), error: String(decoding: stderr, as: UTF8.self))
        } catch { return GitResult(status: -1, output: "", error: error.localizedDescription) }
    }.value
}

struct ContentView: View {
    @StateObject private var model = AppModel()
    var body: some View {
        VStack(alignment: .leading, spacing: 19) {
            HStack(spacing: 13) {
                if let iconURL = Bundle.main.url(forResource: "EquivalentPR", withExtension: "icns"),
                   let appIcon = NSImage(contentsOf: iconURL) {
                    Image(nsImage: appIcon).resizable().interpolation(.high).scaledToFit()
                        .frame(width: 54, height: 54).clipShape(RoundedRectangle(cornerRadius: 12))
                } else {
                    Image(systemName: "arrow.triangle.branch").font(.system(size: 28, weight: .medium)).foregroundStyle(.blue)
                        .frame(width: 54, height: 54).background(.blue.opacity(0.10), in: RoundedRectangle(cornerRadius: 15))
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text("Equivalent PR Branch").font(.title2.bold())
                    Text("Prepare the same change for another target branch.").foregroundStyle(.secondary)
                }
                Spacer()
            }
            VStack(alignment: .leading, spacing: 12) {
                Text("REPOSITORY").font(.caption.bold()).foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Image(systemName: "folder").foregroundStyle(.secondary)
                    Text(model.repository.isEmpty ? "Choose a Git repository" : model.repository).lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading).help(model.repository)
                    Button("Choose…") { model.chooseRepository() }
                    Button { model.loadBranches() } label: { Image(systemName: "arrow.clockwise") }.help("Reload branches")
                        .disabled(model.repository.isEmpty || model.busy)
                }.padding(10).background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 9))
            }
            Divider()
            VStack(alignment: .leading, spacing: 15) {
                HStack { Text("PR setup").font(.headline); Spacer(); Text("LOCAL BRANCHES").font(.caption2.bold()).foregroundStyle(.secondary) }
                branchRow("Current branch", selection: $model.currentBranch, branches: model.currentBranches, placeholder: "Choose source branch", showNonLocal: $model.showNonLocalCurrent)
                branchRow("PR target", selection: $model.targetBranch, branches: model.targetBranches, placeholder: "Choose target branch", showNonLocal: $model.showNonLocalTarget, recents: model.frequentTargets)
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Text("NEW BRANCH NAME").font(.caption.bold()).foregroundStyle(.secondary)
                HStack(spacing: 9) {
                    Image(systemName: "arrow.turn.down.right").foregroundStyle(.secondary)
                    TextField("Branch name", text: $model.newBranchName)
                        .font(.system(.body, design: .monospaced).weight(.medium)).textFieldStyle(.plain)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button { model.updateSuggestedName() } label: { Image(systemName: "arrow.counterclockwise") }.help("Reset to suggested name").disabled(model.suggestedName.isEmpty)
                    Button { model.copyBranch() } label: { Image(systemName: "doc.on.doc") }.help("Copy branch name").disabled(model.newBranchName.isEmpty)
                }.padding(11).background(.blue.opacity(0.07), in: RoundedRectangle(cornerRadius: 9))
            }
            HStack(spacing: 10) {
                Label(model.status, systemImage: model.isError ? "xmark.circle.fill" : "checkmark.circle.fill")
                    .font(.callout).foregroundStyle(model.isError ? .red : .green).lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                if model.canPush { Button("Push") { model.pushBranch() }.disabled(model.busy) }
                Button("Create Branch") { model.createBranch() }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(model.busy || !model.canCreate)
            }
        }
        .padding(24).frame(minWidth: 640, idealWidth: 680, minHeight: 505, idealHeight: 525)
        .onChange(of: model.targetBranch) { _, _ in model.saveTarget(); model.updateSuggestedName(); model.canPush = false }
        .onChange(of: model.currentBranch) { _, _ in model.updateSuggestedName(); model.canPush = false }
        .onAppear { if !model.repository.isEmpty { model.loadBranches() } }
    }

    private func branchRow(_ label: String, selection: Binding<String>, branches: [String], placeholder: String, showNonLocal: Binding<Bool>, recents: [String] = []) -> some View {
        HStack(spacing: 10) {
            Text(label).frame(width: 123, alignment: .leading).foregroundStyle(.secondary)
            SearchableBranchPicker(selection: selection, branches: branches, placeholder: placeholder, recents: recents)
                .frame(maxWidth: .infinity).disabled(model.busy || branches.isEmpty)
            Toggle("Show non-local", isOn: showNonLocal).toggleStyle(.checkbox).font(.caption).fixedSize()
        }
    }
}

struct SearchableBranchPicker: View {
    @Binding var selection: String
    let branches: [String]
    let placeholder: String
    var recents: [String] = []
    @State private var search = ""
    @State private var showing = false
    var body: some View {
        Button { search = ""; showing = true } label: {
            HStack {
                Text(selection.isEmpty ? placeholder : display(selection)).lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.up.chevron.down").font(.caption).foregroundStyle(.secondary)
            }.padding(.horizontal, 10).padding(.vertical, 7).background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 7))
        }.buttonStyle(.plain).popover(isPresented: $showing, arrowEdge: .bottom) {
            VStack(spacing: 8) {
                TextField("Search branches", text: $search).textFieldStyle(.roundedBorder)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        branchSection("Frequently used", values: recents.filter { branches.contains($0) })
                        branchSection("Branches", values: branches.filter { !recents.contains($0) })
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(minWidth: 520, idealWidth: 620, maxWidth: 760, minHeight: 300, idealHeight: 300, maxHeight: 300)
            }.padding(12)
        }
    }
    @ViewBuilder private func branchSection(_ title: String, values: [String]) -> some View {
        let matches = values.filter { search.isEmpty || display($0).localizedCaseInsensitiveContains(search) }
        if !matches.isEmpty {
            Text(title.uppercased()).font(.caption2.bold()).foregroundStyle(.secondary).padding(.horizontal, 8).padding(.top, 5)
            ForEach(matches, id: \.self) { branch in
                Button { selection = branch; showing = false } label: {
                    HStack { Text(display(branch)).lineLimit(1).fixedSize(horizontal: true, vertical: false); Spacer(minLength: 24); if selection == branch { Image(systemName: "checkmark") } }
                        .padding(.horizontal, 8).padding(.vertical, 6).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }
    }
}

@main struct EquivalentPRApp: App {
    init() {
        if let url = Bundle.main.url(forResource: "EquivalentPR", withExtension: "icns"), let icon = NSImage(contentsOf: url) {
            NSApplication.shared.applicationIconImage = icon
        }
    }
    var body: some Scene { WindowGroup { ContentView() }.windowResizability(.contentSize) }
}
