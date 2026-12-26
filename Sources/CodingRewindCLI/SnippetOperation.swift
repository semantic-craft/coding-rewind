// SPDX-License-Identifier: MIT

import CodingRewindCore
import Foundation

enum RepositoryAccess {
    case read, write

    func check(_ mode: () throws -> AIAccessMode) throws {
        guard self == .write else { return }
        guard try mode() == .readWrite else {
            throw RewindError.aiWriteDisabled
        }
    }
}

// Only operations shared with MCP belong here. Physical deletion is a CLICommand only.
enum SnippetOperation: String, CaseIterable {
    case list = "list_snippets"
    case search = "search_snippets"
    case get = "get_snippet"
    case archive = "archive_snippet"
    case create = "create_snippet"
    case update = "update_snippet_metadata"
    case note = "append_snippet_note"
    case listPlaces = "list_places"
    case upsertPlace = "upsert_place"
    case applyGraph = "apply_knowledge_graph"
    case tensions = "list_knowledge_tensions"
    case triageDuplicates = "triage_duplicates"

    var access: RepositoryAccess {
        switch self {
        case .list, .search, .get, .listPlaces, .tensions, .triageDuplicates: .read
        case .archive, .create, .update, .note, .upsertPlace, .applyGraph: .write
        }
    }
}

extension CLICommand {
    var repositoryAccess: (access: RepositoryAccess, dataDir: String?, json: Bool)? {
        switch self {
        case .help, .version, .installPath, .mcp: nil
        case let .list(_, _, dir, json): (SnippetOperation.list.access, dir, json)
        case let .search(_, _, dir, json): (SnippetOperation.search.access, dir, json)
        case let .get(_, _, dir, json): (SnippetOperation.get.access, dir, json)
        case let .create(_, _, _, dir, json): (SnippetOperation.create.access, dir, json)
        case let .update(_, _, dir, json): (SnippetOperation.update.access, dir, json)
        case let .note(_, _, _, dir, json): (SnippetOperation.note.access, dir, json)
        case let .archive(_, dir, json): (SnippetOperation.archive.access, dir, json)
        case let .delete(_, _, dir, json): (.write, dir, json)
        case let .placeList(_, _, dir, json): (SnippetOperation.listPlaces.access, dir, json)
        case let .placeAdd(_, dir, json): (SnippetOperation.upsertPlace.access, dir, json)
        case let .linkAdd(_, _, _, _, dir, json), let .linkRemove(_, _, _, dir, json):
            (SnippetOperation.applyGraph.access, dir, json)
        case let .tensions(_, _, _, _, dir, json): (SnippetOperation.tensions.access, dir, json)
        case let .sleep(action, dir, json):
            switch action {
            case .triage(_, apply: false), .batches:
                (.read, dir, json)
            case .triage(_, apply: true), .undo:
                (.write, dir, json)
            }
        }
    }
}

func resolveAntigravityCreateContext(
    _ input: SnippetCreateInput,
    homeDirectory: URL?
) async -> SnippetCreateInput {
    guard input.sourcePlatform.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "antigravity",
          input.conversationContext == nil,
          let sourceURL = input.sourceURL,
          let convID = AntigravityConversationID(sourceURL: sourceURL),
          let homeDirectory else {
        return input
    }
    var enriched = input
    let preferredRole: ConversationContextSlicer.Role? = input.messageAnchor?.role.map {
        $0 == .user ? .user : .assistant
    }
    enriched.conversationContext = await AntigravityCaptureContext(homeDirectory: homeDirectory).resolve(
        conversationID: convID,
        selectedText: input.text,
        sessionTitle: input.sourceTitle ?? "Antigravity",
        preferredStepIndex: input.messageAnchor?.stepIndex,
        preferredRole: preferredRole
    )
    return enriched
}
