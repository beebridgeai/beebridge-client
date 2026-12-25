import Foundation

enum OAuthPage {
    private static let template: String? = {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle.main
        #endif
        let url = bundle.url(forResource: "callback", withExtension: "html", subdirectory: "Assets")
            ?? bundle.url(forResource: "callback", withExtension: "html")
        return url.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
    }()

    static func response(_ callback: AccountOAuthLoopback.Callback?) -> Data {
        let title: String
        let message: String
        let success: Bool
        switch callback {
        case .code:
            (title, message, success) = ("授权成功", "请返回蜂桥客户端查看连接状态。", true)
        case .error("access_denied"):
            (title, message, success) = ("已取消授权", "请返回蜂桥客户端重新授权。", false)
        case .error:
            (title, message, success) = ("授权未完成", "请返回蜂桥客户端查看详情。", false)
        case nil:
            (title, message, success) = ("授权请求无效", "请从蜂桥客户端重新发起授权。", false)
        }
        let nonce = UUID().uuidString
        let body = template?
            .replacingOccurrences(of: "{{nonce}}", with: nonce)
            .replacingOccurrences(of: "{{title}}", with: title)
            .replacingOccurrences(of: "{{message}}", with: message)
            .replacingOccurrences(of: "{{state}}", with: success ? "" : "notice")
            .replacingOccurrences(of: "{{url}}", with: "beebridge://open")
            .replacingOccurrences(of: "{{mac}}", with: "true")
            ?? "<!doctype html><meta charset=utf-8><h1>\(title)</h1><p>\(message)</p>"
        let policy = "default-src 'none'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'; " +
            "img-src data:; style-src 'nonce-\(nonce)'; script-src 'nonce-\(nonce)'"
        let status = callback == nil ? "400 Bad Request" : "200 OK"
        return Data([
            "HTTP/1.1 \(status)",
            "Content-Type: text/html; charset=utf-8",
            "Content-Length: \(body.utf8.count)",
            "Cache-Control: no-store",
            "Content-Security-Policy: \(policy)",
            "Referrer-Policy: no-referrer",
            "X-Content-Type-Options: nosniff",
            "Connection: close",
            "",
            body
        ].joined(separator: "\r\n").utf8)
    }
}
