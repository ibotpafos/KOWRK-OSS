import CoreGraphics

struct WorkspacePeekPlacement {
    let screen: CGRect
    let workArea: CGRect
    let notch: CGRect?

    func frame(expanded: Bool, chatCount: Int, ringing: Bool = false) -> CGRect {
        let available = notch == nil ? workArea : screen
        let compactWidth = notch.map { $0.width + 108 } ?? 124
        let width = min(expanded ? max(340, compactWidth) : compactWidth, available.width)
        let previewHeight: CGFloat = ringing ? 126 : 146 + 42 * CGFloat(min(max(chatCount, 1), 3))
        if let notch {
            let height = min(notch.height + (expanded ? previewHeight : 0), notch.maxY - screen.minY)
            let x = min(max(notch.midX - width / 2, available.minX), available.maxX - width)
            return CGRect(x: x, y: notch.maxY - height, width: width, height: height)
        }
        if ringing {
            let height = min(expanded ? previewHeight : 30, workArea.height)
            return CGRect(x: workArea.midX - width / 2, y: workArea.maxY - height, width: width, height: height)
        }
        let top = workArea.maxY - min(64, max(0, workArea.height - 30))
        let height = min(expanded ? previewHeight : 30, top - workArea.minY)
        return CGRect(x: workArea.maxX - width, y: top - height, width: width, height: height)
    }
}
