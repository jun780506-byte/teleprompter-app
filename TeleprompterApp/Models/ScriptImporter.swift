import Foundation
import UIKit

// MARK: - 稿件导入（txt / Word .docx .doc / rtf，尽力而为，不引入第三方库）
//
// - txt：依次尝试 UTF-8、UTF-16、GB18030（Windows 记事本常见的中文编码）。
// - rtf：用系统 UIKit 的 NSAttributedString 文档读取能力；iOS 无 officeOpenXML/docFormat，docx/doc 给中文提示，
//   在主线程执行，文件通常很小，不会卡顿；失败时返回中文错误，不崩溃。

enum ScriptImportError: LocalizedError {
    case unsupported(String)
    case unreadable(String)
    case empty

    var errorDescription: String? {
        switch self {
        case .unsupported(let ext):
            return "暂不支持 .\(ext) 格式。iOS 系统无法直接解析 Word 文档，请在 Word 里另存为 .txt 或 .rtf 后再导入，或复制文字用「粘贴导入」。"
        case .unreadable(let message):
            return "文件读取失败：\(message)。可以试试复制文字后用「粘贴导入」。"
        case .empty:
            return "文件里没有读到文字。"
        }
    }
}

enum ScriptImporter {
    static let importableExtensions: [String] = ["txt", "md", "text", "docx", "doc", "rtf"]

    /// 导入稿件默认标题里的时间戳（“粘贴导入 12-27 14:05”）
    static let stampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter
    }()

    /// 从文件 URL 读出纯文本（支持安全作用域 URL）
    static func importText(from url: URL) throws -> String {
        let ext = url.pathExtension.lowercased()
        let needsScope = url.startAccessingSecurityScopedResource()
        defer {
            if needsScope { url.stopAccessingSecurityScopedResource() }
        }

        switch ext {
        case "txt", "md", "text":
            guard let text = readPlainText(url), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ScriptImportError.unreadable("编码无法识别")
            }
            return text
        case "docx", "doc":
            // NSAttributedString.DocumentType 在 iOS 上没有 officeOpenXML/docFormat（仅 macOS）
            throw ScriptImportError.unsupported(ext)
        case "rtf":
            return try readRichDocument(url, type: .rtf)
        default:
            // 未知扩展名：先当纯文本试，再当 rtf 试
            if let text = readPlainText(url), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return text
            }
            if let text = try? readRichDocument(url, type: .rtf) {
                return text
            }
            throw ScriptImportError.unsupported(ext.isEmpty ? "未知" : ext)
        }
    }

    /// 从剪贴板文字生成稿件正文（统一换行、去掉常见乱码控制符）
    static func normalizePastedText(_ raw: String) -> String {
        var text = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
        // 连续 3 个以上换行压成 2 个
        while text.contains("\n\n\n") {
            text = text.replacingOccurrences(of: "\n\n\n", with: "\n\n")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 从正文推断标题：优先第一行（不超过 24 字），否则用兜底标题
    static func makeTitle(from text: String, fallback: String) -> String {
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: "**", with: "")
                .trimmingCharacters(in: CharacterSet(charactersIn: "# "))
            if trimmed.isEmpty { continue }
            if trimmed.count > 24 {
                return String(trimmed.prefix(24)) + "…"
            }
            return trimmed
        }
        return fallback
    }

    // MARK: - 私有

    private static func readPlainText(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        if let text = String(data: data, encoding: .utf8) { return text }
        if let text = String(data: data, encoding: .utf16) { return text }
        if let text = String(data: data, encoding: .utf16LittleEndian) { return text }
        if let text = String(data: data, encoding: .utf16BigEndian) { return text }
        let gb18030 = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        )
        if let text = String(data: data, encoding: gb18030) { return text }
        if let text = String(data: data, encoding: .isoLatin1) { return text }
        return nil
    }

    private static func readRichDocument(_ url: URL, type: NSAttributedString.DocumentType) throws -> String {
        let options: [NSAttributedString.DocumentReadingOptionKey: Any] = [.documentType: type]
        let attributed: NSAttributedString
        do {
            attributed = try NSAttributedString(url: url, options: options, documentAttributes: nil)
        } catch {
            throw ScriptImportError.unreadable(error.localizedDescription)
        }
        let text = normalizePastedText(attributed.string)
        guard !text.isEmpty else { throw ScriptImportError.empty }
        return text
    }
}
