import AppKit

extension NSAlert {
    convenience init(_ message: String, detail: String, buttons: [String] = []) {
        self.init()
        messageText = message
        informativeText = detail
        for title in buttons { addButton(withTitle: title) }
    }

    /// Asks for a password, with `option` below the field; `action` names the button. Nil when cancelled.
    static func askPassword(_ message: String, detail: String, isRetry: Bool, action: String, option: NSButton? = nil) -> String? {
        let alert = NSAlert(message, detail: detail, buttons: [action, L10n.text("Cancel")])
        alert.alertStyle = isRetry ? .warning : .informational
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        if let option {
            let stack = NSStackView(views: [field, option])
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.frame = NSRect(x: 0, y: 0, width: 260, height: 52)
            alert.accessoryView = stack
        } else {
            alert.accessoryView = field
        }
        alert.window.initialFirstResponder = field
        return alert.runModal() == .alertFirstButtonReturn ? field.stringValue : nil
    }
}
