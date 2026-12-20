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

func scrollToTop(in element: AXUIElement) -> Bool {
    for child in (attribute(element, "AXChildren") as? [AXUIElement] ?? []).reversed() {
        if scrollToTop(in: child) { return true }
    }
    var actions: CFArray?
    AXUIElementCopyActionNames(element, &actions)
    return (actions as? [String])?.contains("AXScrollToTop") == true
        && AXUIElementPerformAction(element, "AXScrollToTop" as CFString) == .success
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
let title = args[2] == "workspace" ? "Коврик" : args[2]
let window = windows.first {
    (attribute($0, "AXIdentifier") as? String) == args[2]
        || (attribute($0, "AXTitle") as? String) == title
}
if args[3] == "scroll-top" {
    exit(window.map(scrollToTop) == true ? 0 : 1)
}
if args[3] == "window-id" {
    guard let window, let origin = position(window),
          let entries = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]],
          let id = entries.first(where: { entry in
              guard entry[kCGWindowOwnerPID as String] as? Int == Int(args[1]),
                    entry[kCGWindowLayer as String] as? Int == 0,
                    let bounds = entry[kCGWindowBounds as String] as? NSDictionary,
                    let rect = CGRect(dictionaryRepresentation: bounds) else { return false }
              return rect.origin == origin
          })?[kCGWindowNumber as String] as? Int else { exit(2) }
    print(id)
    exit(0)
}
if args.count > 4, args[4] == "scroll-value" {
    guard let window, let scroll = field(in: window, identifiedBy: args[3]),
          let bar = attribute(scroll, "AXVerticalScrollBar"), CFGetTypeID(bar) == AXUIElementGetTypeID()
    else { exit(2) }
    let scrollbar = bar as! AXUIElement
    if args.count == 5 {
        guard let value = attribute(scrollbar, "AXValue") as? Double else { exit(2) }
        print(value)
    } else {
        for argument in args.dropFirst(5) {
            guard let value = Double(argument),
                  AXUIElementSetAttributeValue(scrollbar, kAXValueAttribute as CFString, value as CFNumber) == .success
            else { exit(2) }
        }
    }
    exit(0)
}
if args.count > 4, ["value", "title", "set-value"].contains(args[4]) {
    guard let window, let match = field(in: window, identifiedBy: args[3]) else { exit(1) }
    if args[4] == "value" {
        print(attribute(match, "AXValue") as? String ?? "")
        exit(0)
    }
    if args[4] == "title" {
        print(attribute(match, "AXTitle") as? String ?? attribute(match, "AXDescription") as? String ?? "")
        exit(0)
    }
    guard AXUIElementSetAttributeValue(match, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
    else { exit(2) }
    exit(AXUIElementSetAttributeValue(match, kAXValueAttribute as CFString, args[5] as CFString) == .success ? 0 : 2)
}
if args.count > 4, args[4] == "top-inset" {
    guard let window, let match = button(in: window, named: args[3]) ?? field(in: window, identifiedBy: args[3]),
          let origin = position(window), let point = position(match) else { exit(2) }
    print(point.y - origin.y)
    exit(0)
}
if args.count > 4, args[4] == "frame" {
    guard let window, let match = button(in: window, named: args[3]) ?? field(in: window, identifiedBy: args[3]),
          let point = position(match), let value = attribute(match, "AXSize"), CFGetTypeID(value) == AXValueGetTypeID()
    else { exit(2) }
    var size = CGSize.zero
    guard AXValueGetValue(value as! AXValue, .cgSize, &size) else { exit(2) }
    print(point.x, point.y, size.width, size.height)
    exit(0)
}
guard let window, let match = button(in: window, named: args[3]) else {
    if args.count > 4 { fputs("Button not found: \(args[3])\n", stderr) }
    exit(1)
}
if args.count > 4 {
    if args[4] == "enabled" {
        exit((attribute(match, "AXEnabled") as? Bool) == true ? 0 : 1)
    }
    if args[4] == "size" {
        guard let value = attribute(match, "AXSize"), CFGetTypeID(value) == AXValueGetTypeID()
        else { exit(2) }
        var size = CGSize.zero
        guard AXValueGetValue(value as! AXValue, .cgSize, &size) else { exit(2) }
        print(size.width, size.height)
        exit(0)
    }
    let result = AXUIElementPerformAction(match, kAXPressAction as CFString)
    guard result == .success else {
        fputs("AXPress failed: \(result.rawValue)\n", stderr)
        exit(2)
    }
}
