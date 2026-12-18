import Foundation

/// Group adjacent pictures at display time only. The file cache, text search,
/// copy, and history keep their original block IDs and paths.
public struct ReplyRun: Identifiable {
    public let blocks: ArraySlice<StyledBlock>
    public var id: Int { blocks.first!.id }
    public var first: StyledBlock { blocks.first! }

    public static func group(_ blocks: [StyledBlock], galleries: Bool) -> [ReplyRun] {
        func photo(_ block: StyledBlock) -> Bool {
            block.kind == .file && isPicture(block.raw)
        }
        var runs = [ReplyRun]()
        var start = blocks.startIndex
        while start < blocks.endIndex {
            var end = start + 1
            let first = blocks[start]
            if galleries, !first.showsSearchMatches, first.presentation == .places || first.presentation == .products {
                // A complete set in table order. A partial or ambiguous set
                // remains an independent gallery rather than guessing matches.
                var stop = end
                while stop < blocks.endIndex && photo(blocks[stop]) { stop += 1 }
                if stop - end == first.cells.count - 1 { end = stop }
            } else if galleries && photo(first) {
                while end < blocks.endIndex && photo(blocks[end]) { end += 1 }
            }
            runs.append(ReplyRun(blocks: blocks[start..<end]))
            start = end
        }
        return runs
    }

    public static func isPicture(_ path: String) -> Bool {
        ["png", "jpg", "jpeg", "gif", "webp", "heic", "bmp", "tiff", "tif"].contains((path as NSString).pathExtension.lowercased())
    }
}
