import Foundation

/// Lightweight Jinja2-compatible renderer supporting the exact constructs used in `app/templates/*.html`:
/// - `{% extends "base.html" %}`
/// - `{% block name %}...{% endblock %}`
/// - `{{ request.url_for('static', path='...') }}`
/// - `{{ cache_version }}`
/// - `{{ 'true' if show_clipboard_only is defined and show_clipboard_only else 'false' }}`
/// - `{{ default_view if default_view is defined else 'file' }}`
/// - `{% if default_view == 'file' %}display: none;{% endif %}`
public struct TemplateRenderer: Sendable {
    public let templatesDir: URL?
    public let cacheVersion: String

    public init(templatesDir: URL?, cacheVersion: String = String(Int(Date().timeIntervalSince1970), radix: 16)) {
        self.templatesDir = templatesDir
        self.cacheVersion = cacheVersion
    }

    public struct Context: Sendable {
        public let defaultView: String?
        public let showClipboardOnly: Bool?

        public init(defaultView: String? = nil, showClipboardOnly: Bool? = nil) {
            self.defaultView = defaultView
            self.showClipboardOnly = showClipboardOnly
        }
    }

    public func render(templateName: String, context: Context = Context()) throws -> String {
        guard let templatesDir else {
            throw TemplateError.templatesDirectoryMissing
        }

        let childURL = templatesDir.appendingPathComponent(templateName)
        let childRaw = try String(contentsOf: childURL, encoding: .utf8)

        var output = childRaw
        if let parentName = extractExtends(from: childRaw) {
            let parentURL = templatesDir.appendingPathComponent(parentName)
            let parentRaw = try String(contentsOf: parentURL, encoding: .utf8)
            let childBlocks = extractBlocks(from: childRaw)
            output = replaceBlocks(in: parentRaw, with: childBlocks)
        }

        return evaluateExpressions(in: output, context: context)
    }

    private func extractExtends(from source: String) -> String? {
        let pattern = #"\{%\s*extends\s+["']([^"']+)["']\s*%\}"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)),
              let range = Range(match.range(at: 1), in: source) else {
            return nil
        }
        return String(source[range])
    }

    private func extractBlocks(from source: String) -> [String: String] {
        let pattern = #"\{%\s*block\s+([A-Za-z0-9_]+)\s*%\}([\s\S]*?)\{%\s*endblock\s*%\}"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [:] }
        var blocks: [String: String] = [:]
        for match in regex.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
            if let nameRange = Range(match.range(at: 1), in: source),
               let bodyRange = Range(match.range(at: 2), in: source) {
                blocks[String(source[nameRange])] = String(source[bodyRange])
            }
        }
        return blocks
    }

    private func replaceBlocks(in parent: String, with childBlocks: [String: String]) -> String {
        let pattern = #"\{%\s*block\s+([A-Za-z0-9_]+)\s*%\}([\s\S]*?)\{%\s*endblock\s*%\}"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return parent }
        var result = parent
        let matches = regex.matches(in: parent, range: NSRange(parent.startIndex..., in: parent)).reversed()
        for match in matches {
            guard let fullRange = Range(match.range, in: result),
                  let nameRange = Range(match.range(at: 1), in: result),
                  let defaultRange = Range(match.range(at: 2), in: result) else {
                continue
            }
            let blockName = String(result[nameRange])
            let replacement = childBlocks[blockName] ?? String(result[defaultRange])
            result.replaceSubrange(fullRange, with: replacement)
        }
        return result
    }

    private func evaluateExpressions(in template: String, context: Context) -> String {
        var result = template

        // 1. {{ request.url_for('static', path='...') }} -> /static/<path>
        let urlForPattern = #"\{\{\s*request\.url_for\(\s*['"]static['"]\s*,\s*path\s*=\s*['"]([^'"]+)['"]\s*\)\s*\}\}"#
        if let regex = try? NSRegularExpression(pattern: urlForPattern) {
            let matches = regex.matches(in: result, range: NSRange(result.startIndex..., in: result)).reversed()
            for match in matches {
                if let fullRange = Range(match.range, in: result),
                   let pathRange = Range(match.range(at: 1), in: result) {
                    let assetPath = String(result[pathRange]).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    result.replaceSubrange(fullRange, with: "/static/\(assetPath)")
                }
            }
        }

        // 2. {{ cache_version }}
        result = result.replacingOccurrences(
            of: #"\{\{\s*cache_version\s*\}\}"#,
            with: cacheVersion,
            options: .regularExpression
        )

        // 3. {{ 'true' if show_clipboard_only is defined and show_clipboard_only else 'false' }}
        let showClipboardValue = (context.showClipboardOnly == true) ? "true" : "false"
        result = result.replacingOccurrences(
            of: #"\{\{\s*'true'\s+if\s+show_clipboard_only\s+is\s+defined\s+and\s+show_clipboard_only\s+else\s+'false'\s*\}\}"#,
            with: showClipboardValue,
            options: .regularExpression
        )

        // 4. {{ default_view if default_view is defined else 'file' }}
        let defaultViewValue = context.defaultView ?? "file"
        result = result.replacingOccurrences(
            of: #"\{\{\s*default_view\s+if\s+default_view\s+is\s+defined\s+else\s+'file'\s*\}\}"#,
            with: defaultViewValue,
            options: .regularExpression
        )

        // 5. {% if default_view == 'file' %}...{% endif %}
        let ifDefaultFilePattern = #"\{%\s*if\s+default_view\s*==\s*['"]file['"]\s*%\}([\s\S]*?)\{%\s*endif\s*%\}"#
        if let regex = try? NSRegularExpression(pattern: ifDefaultFilePattern) {
            let matches = regex.matches(in: result, range: NSRange(result.startIndex..., in: result)).reversed()
            for match in matches {
                if let fullRange = Range(match.range, in: result),
                   let bodyRange = Range(match.range(at: 1), in: result) {
                    let replacement = (context.defaultView == "file") ? String(result[bodyRange]) : ""
                    result.replaceSubrange(fullRange, with: replacement)
                }
            }
        }

        return result
    }

    public enum TemplateError: Error, LocalizedError {
        case templatesDirectoryMissing

        public var errorDescription: String? {
            switch self {
            case .templatesDirectoryMissing:
                return "Bundled app/templates directory could not be located."
            }
        }
    }
}
