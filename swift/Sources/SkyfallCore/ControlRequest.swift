import Foundation

/// These words translate only for a rule that found its control. In particular,
/// a search box is not a request to open a URL or to press Return.
struct ControlWords: Sendable {
    let commands: CommandWords
}

/// The control a rule chose by itself. When it cannot tell which one is meant,
/// it leaves the request to the rules and the model that can ask.
public enum ControlRequest: Sendable {
    case button(String)
    case textField(inBrowser: Bool)
    case searchField
    /// The field that has the focus, whatever other fields there are.
    case focusedField(inBrowser: Bool)

    public var isAtCursor: Bool {
        if case .focusedField = self { return true }
        return false
    }

    private func matches(_ element: Element) -> Bool {
        guard element.enabled, element.menu == nil, element.on == nil, element.width > 0, element.height > 0
        else { return false }
        switch self {
        case .button(let name):
            return element.role == "AXButton" && normalizeLabel(element.label) == name
        case .textField, .focusedField:
            return (isTextField(element.role) || element.role == SECURE_TEXT_ROLE)
                && !isAddressBarLabel(element.label)
        case .searchField:
            return searchFieldTarget([element]) != nil
        }
    }

    private func eligible(_ element: Element) -> Bool {
        if case .button = self { return true }
        guard isTextField(element.role), !element.label.isEmpty, !isSecretField(element.label) else { return false }
        let info = field(of: element)
        if info.secure { return false }
        guard Set(words(element.label)).isDisjoint(with: ["address", "adresse", "url", "otp", "pin", "cvv", "cvc"])
        else { return false }
        switch self {
        case .textField(inBrowser: false), .focusedField(inBrowser: false): return true
        default: return element.ref == nil || info.inPage
        }
    }

    /// The only control on screen that fits the request.
    fileprivate func target(in elements: [Element]) -> Element? {
        let choices = elements.filter(matches)
        guard choices.count == 1, eligible(choices[0]) else { return nil }
        return choices[0]
    }

    /// A second field can invalidate "type" even if its label differs.
    /// Repeat the rule's selection before writing: on the live tree, or for
    /// the focused field on the one that has the focus now.
    public func recheck(_ target: Element, in elements: [Element], focused: Element?) -> Element? {
        if case .focusedField = self {
            guard let focused, self.target(in: [focused]) != nil,
                case .found = relocateExactly(target, in: [focused])
            else { return nil }
            return target
        }
        guard let current = self.target(in: elements), target.label == current.label, target.dialog == current.dialog,
            case .found = relocateExactly(target, in: [current])
        else { return nil }
        return current
    }
}

func controlPlan(_ args: ActArgs, elements: [Element], frontApp: FrontAppInfo?, keymap: Keymap?) -> InstantPlan? {
    let task = withoutPoliteOpening(args.task)
    let elements = elements + args.overflow
    func plan(_ control: ControlRequest, _ action: PlannedAction) -> InstantPlan {
        InstantPlan(steps: [action], continues: false, note: nil, requiredControl: control)
    }
    for language in Language.all {
        guard let controls = language.controlCommands, let command = controls.commands.english(for: task) else { continue }
        if command.hasPrefix("click the button ") {
            let name = normalizeLabel(withoutPoliteEnding(String(command.dropFirst("click the button ".count))))
            let control = ControlRequest.button(name)
            guard !name.isEmpty, let target = control.target(in: elements) else { return nil }
            return plan(control, .click(element: target, x: target.center.x, y: target.center.y))
        }
        guard let frontApp, !isTerminalApp(frontApp.name, bundleId: frontApp.bundleId),
            !runsCode(name: frontApp.name, bundleId: frontApp.bundleId)
        else { return nil }
        let browser = frontApp.bundleId.map { keymap?.browsers.contains($0) == true } ?? false
        let verb = command.hasPrefix("type ") ? "type " : "search for "
        guard command.hasPrefix(verb), verb == "type " || browser else { return nil }
        let text = String(command.dropFirst(verb.count))
        guard text.first?.isWhitespace == false, !text.hasSuffix("?"), text.count <= 256,
            text.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
        else { return nil }
        var control = verb == "type " ? ControlRequest.textField(inBrowser: browser) : .searchField
        var choices = elements
        if verb == "type " {
            let focused = args.focused?()
            if let focused, isTextField(focused.role) || focused.role == SECURE_TEXT_ROLE {
                control = .focusedField(inBrowser: browser)
                // The walk of the screen leaves out a field without a name.
                if case .found(let walked) = relocateExactly(focused, in: elements) {
                    choices = [walked]
                } else {
                    choices = [focused]
                }
            } else if !browser, focused == nil || focused?.role == "AXWebArea" {
                // The body of a message can be a page, and a page takes a
                // while to say where the cursor is. The one field with a name,
                // such as the subject, is not the place then.
                return nil
            }
        }
        return control.target(in: choices).map { plan(control, .type(text: text, into: $0)) }
    }
    return nil
}
