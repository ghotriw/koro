import Foundation

struct XMLName: Hashable {
    var namespace: String
    var local: String
}

enum XMLNode {
    case element(XMLTag)
    case text(String)
}

enum XMLNamespace {
    static let xml = "http://www.w3.org/XML/1998/namespace"
    static let epub = "http://www.idpf.org/2007/ops"
    static let xlink = "http://www.w3.org/1999/xlink"
    static let container = "urn:oasis:names:tc:opendocument:xmlns:container"
}

/// A parsed element. Names are compared by local name, lowercased: XHTML is lowercase, and `svg:image` and `html:img`
/// do not collide in practice.
final class XMLTag {
    let name: String
    let namespace: String
    var attributes: [XMLName: String]
    var children: [XMLNode] = []

    init(name: String, namespace: String, attributes: [XMLName: String]) {
        self.name = name
        self.namespace = namespace
        self.attributes = attributes
    }

    /// An attribute without a namespace.
    func attribute(_ local: String) -> String? { attributes[XMLName(namespace: "", local: local)] }

    func attribute(_ local: String, in namespace: String) -> String? {
        attributes[XMLName(namespace: namespace, local: local)]
    }

    var childElements: [XMLTag] {
        children.compactMap { if case .element(let element) = $0 { element } else { nil } }
    }

    func firstChild(_ name: String) -> XMLTag? { childElements.first { $0.name == name } }

    func children(named name: String) -> [XMLTag] { childElements.filter { $0.name == name } }

    /// The first descendant, depth first, in document order.
    func firstDescendant(_ name: String) -> XMLTag? {
        for child in childElements {
            if child.name == name { return child }
            if let found = child.firstDescendant(name) { return found }
        }
        return nil
    }

    func descendants(named name: String) -> [XMLTag] {
        var result: [XMLTag] = []
        for child in childElements {
            if child.name == name { result.append(child) }
            result.append(contentsOf: child.descendants(named: name))
        }
        return result
    }

    /// All text below, without any whitespace handling.
    var rawText: String {
        var result = ""
        for child in children {
            switch child {
            case .text(let text): result += text
            case .element(let element): result += element.rawText
            }
        }
        return result
    }

    /// Text with ASCII whitespace collapsed and trimmed, as a label.
    var collapsedText: String { collapseWhitespace(removingSoftHyphens(rawText)) }
}

/// A soft hyphen is a hyphenation hint, not text: it splits words for search and speech. Importers remove it.
func removingSoftHyphens(_ text: String) -> String {
    text.unicodeScalars.contains("\u{00AD}")
        ? String(String.UnicodeScalarView(text.unicodeScalars.filter { $0 != "\u{00AD}" })) : text
}

func isASCIIWhitespace(_ scalar: Unicode.Scalar) -> Bool {
    scalar == " " || scalar == "\t" || scalar == "\n" || scalar == "\r" || scalar == "\u{0C}"
}

/// HTML whitespace: runs of ASCII whitespace become one space, the ends are trimmed. A no-break space is not
/// whitespace here and stays as written.
func collapseWhitespace(_ text: String) -> String {
    var result = String.UnicodeScalarView()
    var pendingSpace = false
    for scalar in text.unicodeScalars {
        if isASCIIWhitespace(scalar) {
            pendingSpace = !result.isEmpty
        } else {
            if pendingSpace { result.append(" ") }
            pendingSpace = false
            result.append(scalar)
        }
    }
    return String(result)
}

/// Parses with `XMLParser` only. Entities beyond the five XML ones and numeric references need a DTD this parser
/// does not load, so a file that uses them fails with its path and position instead of being repaired by guessing.
enum XMLTree {
    static func parse(_ data: Data, path: String, maxDepth: Int, xhtmlEntities: Bool = false) throws -> XMLTag {
        var source = data
        if xhtmlEntities {
            do {
                source = try XHTMLEntities.expand(data)
            } catch let unknown as XHTMLEntities.UnknownEntity {
                throw ImportError.unparsableXML(
                    path: path, line: unknown.line, column: unknown.column,
                    message: "unknown entity &\(unknown.name);")
            } catch {
                throw ImportError.unparsableXML(
                    path: path, line: 1, column: 1,
                    message: "the DOCTYPE declares entities of its own, which the importer does not support")
            }
        }
        let parser = XMLParser(data: source)
        let builder = Builder(maxDepth: maxDepth)
        parser.delegate = builder
        parser.shouldProcessNamespaces = true
        parser.shouldReportNamespacePrefixes = true
        parser.shouldResolveExternalEntities = false
        let ok = parser.parse()
        if let failure = builder.failure {
            throw ImportError.unparsableXML(
                path: path, line: parser.lineNumber, column: parser.columnNumber, message: failure)
        }
        guard ok, let root = builder.root else {
            let message = parser.parserError.map { ($0 as NSError).localizedDescription } ?? "no root element"
            throw ImportError.unparsableXML(
                path: path, line: parser.lineNumber, column: parser.columnNumber,
                message: message.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return root
    }

    private final class Builder: NSObject, XMLParserDelegate {
        let maxDepth: Int
        var root: XMLTag?
        var failure: String?
        private var stack: [XMLTag] = []
        private var prefixes: [[String: String]] = [["xml": XMLNamespace.xml]]
        private var pendingPrefixes: [String: String] = [:]
        private var text = ""

        init(maxDepth: Int) { self.maxDepth = maxDepth }

        private func flushText() {
            guard !text.isEmpty, let current = stack.last else {
                text = ""
                return
            }
            if case .text(let previous)? = current.children.last {
                current.children[current.children.count - 1] = .text(previous + text)
            } else {
                current.children.append(.text(text))
            }
            text = ""
        }

        private func fail(_ parser: XMLParser, _ message: String) {
            failure = message
            parser.abortParsing()
        }

        func parser(_ parser: XMLParser, didStartMappingPrefix prefix: String, toURI namespaceURI: String) {
            pendingPrefixes[prefix] = namespaceURI
        }

        func parser(
            _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            flushText()
            var scope = prefixes.last ?? [:]
            for (prefix, uri) in pendingPrefixes { scope[prefix] = uri }
            pendingPrefixes = [:]
            prefixes.append(scope)
            if stack.count >= maxDepth { return fail(parser, "the document nests deeper than \(maxDepth) elements") }

            var attributes: [XMLName: String] = [:]
            for (qualified, value) in attributeDict {
                if let colon = qualified.firstIndex(of: ":") {
                    let prefix = String(qualified[..<colon])
                    let local = String(qualified[qualified.index(after: colon)...])
                    guard let uri = scope[prefix] else { return fail(parser, "the prefix \(prefix) is not declared") }
                    attributes[XMLName(namespace: uri, local: local)] = value
                } else {
                    attributes[XMLName(namespace: "", local: qualified)] = value
                }
            }
            let local = (elementName.split(separator: ":").last.map(String.init) ?? elementName).lowercased()
            let element = XMLTag(name: local, namespace: namespaceURI ?? "", attributes: attributes)
            if let parent = stack.last {
                parent.children.append(.element(element))
            } else if root == nil {
                root = element
            }
            stack.append(element)
        }

        func parser(
            _ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?
        ) {
            flushText()
            _ = stack.popLast()
            _ = prefixes.popLast()
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

        func parser(_ parser: XMLParser, foundCDATA cdata: Data) {
            text += String(decoding: cdata, as: UTF8.self)
        }
    }
}
