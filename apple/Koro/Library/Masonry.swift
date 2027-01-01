import KoroBindings
import SwiftUI

/// Which tile goes into which column: each into the shortest one so far, the first of equal ones.
nonisolated struct MasonryColumns: Equatable {
    private(set) var columns: [[Int]]
    private(set) var heights: [CGFloat]
    let width: CGFloat

    /// `ratios` are the heights of the tiles for a width of 1.
    init(ratios: [CGFloat], in total: CGFloat, minimum: CGFloat, spacing: CGFloat) {
        let count = max(1, Int((total + spacing) / (minimum + spacing)))
        width = max(0, (total - spacing * CGFloat(count - 1)) / CGFloat(count))
        columns = Array(repeating: [], count: count)
        heights = Array(repeating: 0, count: count)
        for (index, ratio) in ratios.enumerated() {
            // A rounding error must not decide between equal columns.
            let shortest = heights.min() ?? 0
            let column = heights.firstIndex { $0 < shortest + 1 } ?? 0
            heights[column] += width * ratio + (columns[column].isEmpty ? 0 : spacing)
            columns[column].append(index)
        }
    }
}

/// Folders as squares and books as 2:3, whatever their covers are: heights that differ by a little look like a mistake.
struct FolderMasonry: View {
    let folders: [Folder]
    let width: CGFloat
    let actions: FolderActions
    let open: (Folder) -> Void

    private static let spacing: CGFloat = 16

    var body: some View {
        let placed = MasonryColumns(ratios: folders.map(ratio), in: width, minimum: 150, spacing: Self.spacing)
        HStack(alignment: .top, spacing: Self.spacing) {
            ForEach(placed.columns.indices, id: \.self) { column in
                LazyVStack(spacing: Self.spacing) {
                    ForEach(placed.columns[column].map { folders[$0] }) { folder in
                        FolderTile(folder: folder, width: placed.width, height: placed.width * ratio(of: folder)) { open(folder) }
                            .contextMenu { FolderMenu(folder: folder, actions: actions) }
                    }
                }
                // Known before the tiles are made, so that the scroll bar does not guess.
                .frame(width: placed.width, height: placed.heights[column], alignment: .top)
            }
        }
    }

    private func ratio(of folder: Folder) -> CGFloat { folder.kind == .book ? 1.5 : 1 }
}

private struct FolderTile: View {
    let folder: Folder
    let width: CGFloat
    let height: CGFloat
    let action: () -> Void

    private var isBook: Bool { folder.kind == .book }

    var body: some View {
        Button(action: action) {
            FolderCover(
                name: folder.name, path: folder.cover, symbol: folder.symbol, isBook: isBook, authors: folder.authors,
                count: folder.itemCount, width: width, height: height)
                .shadow(color: .black.opacity(0.15), radius: 6, y: 3)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(folder.name)
        .accessibilityLabel(folder.name)
        .accessibilityValue(isBook ? folder.authors : "\(folder.itemCount) \(folder.itemCount == 1 ? "item" : "items")")
    }
}

/// A folder or a book as the library shows it, with the cover from its file.
struct FolderCover: View {
    let name: String
    let path: String?
    let symbol: String
    let isBook: Bool
    var authors = ""
    var count: UInt32 = 0
    let width: CGFloat
    let height: CGFloat

    @State private var image: CGImage?
    /// Until then a cover can still come, and no name is drawn that would go again.
    @State private var isLoaded = false
    @Environment(\.displayScale) private var scale

    private struct Request: Equatable {
        let path: String?
        let side: CGFloat
    }

    /// In steps, so that a window that is being resized does not read the file for every point.
    private var request: Request { Request(path: path, side: (max(width, height) * scale / 200).rounded(.up) * 200) }

    var body: some View {
        FolderArt(
            name: name, image: image, symbol: symbol, isBook: isBook, authors: authors, count: count,
            isWaiting: path != nil && !isLoaded, width: width, height: height)
            .task(id: request) { [request] in
                let loaded: CGImage? = if let path = request.path { await Cover.image(path, side: request.side) } else { nil }
                guard !Task.isCancelled else { return }
                (image, isLoaded) = (loaded, true)
            }
    }
}

/// A book is its cover. Everything else has its name on it.
struct FolderArt: View {
    let name: String
    let image: CGImage?
    let symbol: String
    let isBook: Bool
    var authors = ""
    var count: UInt32 = 0
    /// Its cover is still being read.
    var isWaiting = false
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        art
            .frame(width: width, height: height)
            .overlay { if !isBook || (image == nil && !isWaiting) { label } }
            .clipShape(.rect(cornerRadius: isBook ? 8 : 16, style: .continuous))
    }

    @ViewBuilder private var art: some View {
        if let image {
            let picture = Image(decorative: image, scale: 1).resizable()
            if isBook, !isNearlyABook(image) {
                // Cut to a book it would lose its title, so it is shown whole, before itself.
                Color.clear
                    .overlay { picture.scaledToFill().blur(radius: 20, opaque: true).overlay(.black.opacity(0.2)) }
                    .clipped()
                    .overlay { picture.scaledToFit() }
            } else {
                Color.clear.overlay { picture.scaledToFill() }
            }
        } else {
            DrawnCover.background(for: name)
        }
    }

    /// So that only a little of its edges is cut off.
    private func isNearlyABook(_ image: CGImage) -> Bool {
        (1.3...1.75).contains(Double(image.height) / Double(max(image.width, 1)))
    }

    private var label: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top) {
                if image == nil { Image(systemName: symbol).font(.title2).opacity(0.8) }
                Spacer(minLength: 0)
                if !isBook, count > 0 {
                    Text("\(count)")
                        .font(.caption.bold())
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(.black.opacity(0.35), in: .capsule)
                }
            }
            Spacer(minLength: 0)
            Text(name)
                .font(.system(.title3, design: .serif, weight: .bold))
                .lineLimit(isBook ? 6 : 3)
                .minimumScaleFactor(0.7)
            if isBook, !authors.isEmpty { Text(authors).font(.caption).lineLimit(2) }
        }
        .multilineTextAlignment(.leading)
        .foregroundStyle(.white)
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        // White has to be readable on any picture.
        .background(LinearGradient(colors: [.black.opacity(0.1), .black.opacity(0.6)], startPoint: .top, endPoint: .bottom))
    }
}
