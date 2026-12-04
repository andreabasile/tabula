import Foundation
import Observation
import TabulaCore

@MainActor
@Observable
final class AppModel {
    private(set) var connections: [ConnectionConfig] = []
    /// Open connections, in the order of TablePlus's left rail.
    private(set) var workspaces: [WorkspaceModel] = []
    var activeWorkspaceID: UUID?
    /// Set when connections.json cannot be read; shown on the welcome window.
    private(set) var loadError: String?

    let store: ConnectionStore
    let sessionFactory: SessionFactory

    /// Created once, before any session: closes tunnels a crashed run left open.
    private static let tunnelRegistry: TunnelRegistry = {
        let registry = TunnelRegistry(fileURL: TunnelRegistry.defaultFileURL())
        registry.reapOrphans()
        return registry
    }()

    init(store: ConnectionStore = ConnectionStore(fileURL: ConnectionStore.defaultFileURL(), secrets: KeychainSecretStore())) {
        self.store = store
        self.sessionFactory = SessionFactory(
            tokens: CachedTokenProvider(generator: AWSCLITokenGenerator()),
            tunnels: TunnelManager(launcher: SystemScriptLauncher(registry: Self.tunnelRegistry), probe: PostgresProbe())
        )
        reload()
        importFromLaunchEnvironment()
    }

    func reload() {
        do {
            connections = try store.load().sorted { ($0.group, $0.name.lowercased()) < ($1.group, $1.name.lowercased()) }
            loadError = nil
        } catch {
            loadError = error.localizedDescription
        }
    }

    func connection(_ id: UUID) -> ConnectionConfig? {
        connections.first { $0.id == id }
    }

    func save(_ connection: ConnectionConfig, password: String?, keepingStoredPassword: Bool = false) throws {
        try store.save(connection, password: password, keepingStoredPassword: keepingStoredPassword)
        reload()
    }

    func delete(_ id: UUID) throws {
        try store.delete(id)
        reload()
    }

    func duplicate(_ connection: ConnectionConfig) throws {
        var copy = connection
        copy.id = UUID()
        copy.name = String(localized: "\(copy.name) copy")
        try save(copy, password: try store.password(for: connection.id))
    }

    func importConnections(_ items: [ImportedConnection]) throws {
        for item in items { try store.save(item.connection, password: item.password) }
        reload()
    }

    /// TABULA_IMPORT_FILE + TABULA_IMPORT_PASSWORD: import a TablePlus export at launch,
    /// skipping servers already present. Lets the signed app own the Keychain items.
    func importFromLaunchEnvironment() {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["TABULA_IMPORT_FILE"] else { return }
        do {
            let result = try TablePlusImporter.read(Data(contentsOf: URL(fileURLWithPath: path)), password: environment["TABULA_IMPORT_PASSWORD"] ?? "")
            let fresh = result.connections.filter { !isAlreadySaved($0.connection) }
            try importConnections(fresh)
            print("tabula: imported \(fresh.count) connections, \(result.connections.count - fresh.count) already present, \(result.skipped.count) skipped")
        } catch {
            print("tabula: import failed: \(error.localizedDescription)")
        }
    }

    /// Same server, port, user and database as a saved connection: imports skip these.
    func isAlreadySaved(_ connection: ConnectionConfig) -> Bool {
        connections.contains { $0.pointsToSameServer(as: connection) }
    }

    var activeWorkspace: WorkspaceModel? {
        workspaces.first { $0.id == activeWorkspaceID } ?? workspaces.last
    }

    /// Like TablePlus, the same connection can be open more than once.
    @discardableResult
    func openWorkspace(for connection: ConnectionConfig) -> WorkspaceModel {
        let workspace = WorkspaceModel(connection: connection, appModel: self)
        workspaces.append(workspace)
        activeWorkspaceID = workspace.id
        Task { await workspace.start() }
        return workspace
    }

    func closeWorkspace(_ id: UUID) {
        guard let index = workspaces.firstIndex(where: { $0.id == id }) else { return }
        let workspace = workspaces.remove(at: index)
        if activeWorkspaceID == id {
            activeWorkspaceID = workspaces.indices.contains(index) ? workspaces[index].id : workspaces.last?.id
        }
        Task { await workspace.close() }
    }

    func closeAllWorkspaces() {
        workspaces.map(\.id).forEach(closeWorkspace)
    }

    func isOpen(_ connectionID: UUID) -> Bool {
        workspaces.contains { $0.connection.id == connectionID }
    }

    func savedPassword(for id: UUID) -> String? {
        try? store.password(for: id)
    }
}
