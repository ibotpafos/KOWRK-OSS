import AppKit
import ApplicationServices

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var result: CFTypeRef?
    AXUIElementCopyAttributeValue(element, name as CFString, &result)
    return result
}

func position(_ element: AXUIElement) -> CGPoint? {
    guard let value = attribute(element, "AXPosition"), CFGetTypeID(value) == AXValueGetTypeID()
    else { return nil }
    var point = CGPoint.zero
    return AXValueGetValue(value as! AXValue, .cgPoint, &point) ? point : nil
}

func button(in element: AXUIElement, named name: String) -> AXUIElement? {
    if ["AXButton", "AXMenuButton", "AXPopUpButton", "AXMenuItem"].contains(attribute(element, "AXRole") as? String ?? ""),
       ["AXTitle", "AXDescription", "AXHelp", "AXIdentifier"].contains(where: { (attribute(element, $0) as? String) == name }) {
        return element
    }
    for child in attribute(element, "AXChildren") as? [AXUIElement] ?? [] {
        if let match = button(in: child, named: name) { return match }
    }
    return nil
}

func field(in element: AXUIElement, identifiedBy id: String) -> AXUIElement? {
    if (attribute(element, "AXIdentifier") as? String) == id { return element }
    for child in attribute(element, "AXChildren") as? [AXUIElement] ?? [] {
        if let match = field(in: child, identifiedBy: id) { return match }
    }
    return nil
}

let args = CommandLine.arguments
if args[1] == "paste-text" {
    let pasteboard = NSPasteboard.general
    let previous: [NSPasteboardItem] = pasteboard.pasteboardItems?.map { item in
        let copy = NSPasteboardItem()
        for type in item.types {
            if let data = item.data(forType: type) { copy.setData(data, forType: type) }
        }
        return copy
    } ?? []
    let copy = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: true)
    let release = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: false)
    guard let copy, let release else { exit(2) }
    pasteboard.clearContents()
    pasteboard.setString(args[2], forType: .string)
    let change = pasteboard.changeCount
    for event in [copy, release] {
        event.flags = .maskCommand
        event.post(tap: .cghidEventTap)
    }
    Thread.sleep(forTimeInterval: 0.3)
    if pasteboard.changeCount == change {
        pasteboard.clearContents()
        pasteboard.writeObjects(previous)
    }
    exit(0)
}
let app = AXUIElementCreateApplication(pid_t(args[1])!)
let windows = attribute(app, "AXWindows") as? [AXUIElement] ?? []
let title = args[2] == "workspace" ? "KOWRK" : args[2]
let window = windows.first {
    (attribute($0, "AXIdentifier") as? String) == args[2]
        || (attribute($0, "AXTitle") as? String) == title
}
if args.count > 4, ["value", "set-value"].contains(args[4]) {
    guard let window, let match = field(in: window, identifiedBy: args[3]) else { exit(1) }
    if args[4] == "value" {
        print(attribute(match, "AXValue") as? String ?? "")
        exit(0)
    }
    guard AXUIElementSetAttributeValue(match, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
    else { exit(2) }
    exit(AXUIElementSetAttributeValue(match, kAXValueAttribute as CFString, args[5] as CFString) == .success ? 0 : 2)
}
guard let window, let match = button(in: window, named: args[3]) else {
    if args.count > 4 { fputs("Button not found: \(args[3])\n", stderr) }
    exit(1)
}
if args.count > 4 {
    if args[4] == "enabled" {
        exit((attribute(match, "AXEnabled") as? Bool) == true ? 0 : 1)
    }
    if args[4] == "top-inset" {
        guard let origin = position(window), let point = position(match) else { exit(2) }
        print(point.y - origin.y)
        exit(0)
    }
    let result = AXUIElementPerformAction(match, kAXPressAction as CFString)
    guard result == .success else {
        fputs("AXPress failed: \(result.rawValue)\n", stderr)
        exit(2)
    }
}
