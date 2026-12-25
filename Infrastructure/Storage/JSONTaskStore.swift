import Foundation

public actor JSONTaskStore: TaskStoreProtocol {
    private let paths: StoragePaths
    private let tasksURL: URL

    public init(paths: StoragePaths) {
        self.paths = paths
        self.tasksURL = paths.stateDirectory.appendingPathComponent("tasks.json")
    }

    public func save(_ task: TaskRecord) async throws {
        try paths.ensureDirectoriesExist()
        var tasks = try loadTasks()
        if let idx = tasks.firstIndex(where: { $0.id == task.id }) {
            tasks[idx] = task
        } else {
            tasks.append(task)
        }
        tasks.sort { $0.createdAt > $1.createdAt }
        try saveTasks(tasks)
    }

    public func task(id: UUID) async throws -> TaskRecord? {
        try loadTasks().first { $0.id == id }
    }

    public func task(idempotencyKey: String) async throws -> TaskRecord? {
        try loadTasks().first { $0.idempotencyKey == idempotencyKey }
    }

    public func allTasks() async throws -> [TaskRecord] {
        try loadTasks().sorted { $0.createdAt > $1.createdAt }
    }

    private func loadTasks() throws -> [TaskRecord] {
        let fm = FileManager()
        guard fm.fileExists(atPath: tasksURL.path) else {
            return []
        }
        let data = try Data(contentsOf: tasksURL, options: .uncached)
        return try AtomicFileIO.makeDecoder().decode([TaskRecord].self, from: data)
    }

    private func saveTasks(_ tasks: [TaskRecord]) throws {
        let data = try AtomicFileIO.makeEncoder().encode(tasks)
        try AtomicFileIO.writeAtomically(data, to: tasksURL)
    }
}
