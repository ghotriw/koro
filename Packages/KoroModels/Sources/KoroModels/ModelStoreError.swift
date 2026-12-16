public enum ModelStoreError: Error, Equatable, Sendable {
    case invalidManifest(String)
    case unknownModel(String)
    case insufficientSpace(required: Int64)
    case checksumMismatch(path: String)
    case http(status: Int, path: String)
    case network(String)
}
