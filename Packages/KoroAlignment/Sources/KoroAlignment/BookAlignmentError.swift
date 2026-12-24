import Foundation

public enum BookAlignmentError: Error, LocalizedError {
    case invalidInput(String)
    public var errorDescription: String? {
        switch self {
        case .invalidInput(let message): return message
        }
    }
}
