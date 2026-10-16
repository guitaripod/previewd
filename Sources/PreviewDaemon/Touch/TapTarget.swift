import Foundation

/// Finds a thing on the screen by what it says, in the inspector's own account of the screen, so
/// an agent can ask for "Save" instead of working out where Save is.
enum TapTarget {
    struct Found: Equatable {
        var x: Double
        var y: Double
        var description: String
    }

    private struct Candidate {
        var exact: Bool
        var depth: Int
        var found: Found
    }

    static func find(_ wanted: String, tree: Data, hello: Data) -> Found? {
        guard let root = (try? JSONSerialization.jsonObject(with: tree) as? [String: Any])?["root"] as? [String: Any],
            let window = (try? JSONSerialization.jsonObject(with: hello) as? [String: Any])?["window"] as? [String: Any],
            let width = (window["width"] as? NSNumber)?.doubleValue, let height = (window["height"] as? NSNumber)?.doubleValue,
            width > 0, height > 0
        else { return nil }
        let needle = wanted.lowercased()
        var best: Candidate?
        collect(root, depth: 0, needle: needle, width: width, height: height, into: &best)
        return best?.found
    }

    private static func collect(
        _ node: [String: Any], depth: Int, needle: String, width: Double, height: Double, into best: inout Candidate?
    ) {
        if (node["hidden"] as? Bool) == true || ((node["alpha"] as? NSNumber)?.doubleValue ?? 1) < 0.01 { return }
        if let match = match(node, needle: needle), let frame = (node["frame"] as? [NSNumber])?.map(\.doubleValue), frame.count == 4,
            frame[2] > 0, frame[3] > 0
        {
            let x = (frame[0] + frame[2] / 2) / width
            let y = (frame[1] + frame[3] / 2) / height
            if (0...1).contains(x), (0...1).contains(y) {
                let candidate = Candidate(
                    exact: match.exact, depth: depth,
                    found: Found(x: x, y: y, description: "\"\(match.text)\" (\(node["class"] as? String ?? "view"))"))
                if better(candidate, than: best) { best = candidate }
            }
        }
        for child in node["children"] as? [[String: Any]] ?? [] {
            collect(child, depth: depth + 1, needle: needle, width: width, height: height, into: &best)
        }
    }

    private static func better(_ candidate: Candidate, than current: Candidate?) -> Bool {
        guard let current else { return true }
        if candidate.exact != current.exact { return candidate.exact }
        return candidate.depth > current.depth
    }

    private static func match(_ node: [String: Any], needle: String) -> (text: String, exact: Bool)? {
        let accessibility = node["accessibility"] as? [String: Any]
        let words = [
            node["text"] as? String, accessibility?["label"] as? String, accessibility?["identifier"] as? String,
            node["placeholder"] as? String,
        ].compactMap { $0 }
        for word in words where word.lowercased() == needle { return (word, true) }
        for word in words where word.lowercased().contains(needle) { return (word, false) }
        return nil
    }
}
