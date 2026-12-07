import CoreGraphics

@main
enum WorkspacePeekPlacementTests {
    static func main() {
        let laptop = CGRect(x: -1800, y: 160, width: 1728, height: 1117)
        let notch = CGRect(x: -1035, y: 1240, width: 200, height: 37)
        let top = WorkspacePeekPlacement(screen: laptop, workArea: laptop.insetBy(dx: 0, dy: 40), notch: notch)
        let tab = top.frame(expanded: false, chatCount: 1)
        let preview = top.frame(expanded: true, chatCount: 1)
        precondition(tab.midX == notch.midX && preview.midX == tab.midX)
        precondition(tab.width == notch.width + 108)
        precondition(tab.minY == notch.minY && tab.maxY == notch.maxY)
        precondition(preview.maxY == tab.maxY)
        precondition(top.frame(expanded: true, chatCount: 3).height > preview.height)

        let monitor = CGRect(x: 1600, y: -200, width: 1440, height: 900)
        let workArea = CGRect(x: 1600, y: -200, width: 1360, height: 870)
        let edge = WorkspacePeekPlacement(screen: monitor, workArea: workArea, notch: nil)
        let edgeTab = edge.frame(expanded: false, chatCount: 3)
        let edgePreview = edge.frame(expanded: true, chatCount: 3)
        precondition(edgeTab.maxX == workArea.maxX && edgePreview.maxX == edgeTab.maxX)
        precondition(edgePreview.maxY == edgeTab.maxY && workArea.contains(edgePreview))

        let edgeCall = edge.frame(expanded: true, chatCount: 3, ringing: true)
        precondition(edgeCall.midX == workArea.midX && edgeCall.maxY == workArea.maxY)
        precondition(workArea.contains(edgeCall))
        let notchCall = top.frame(expanded: true, chatCount: 3, ringing: true)
        precondition(notchCall.midX == notch.midX && notchCall.maxY == notch.maxY)
        precondition(notchCall.height < preview.height)

        let shortScreen = CGRect(x: laptop.minX, y: 1040, width: laptop.width, height: 237)
        let shortNotched = WorkspacePeekPlacement(screen: shortScreen, workArea: shortScreen, notch: notch)
        precondition(shortScreen.contains(shortNotched.frame(expanded: true, chatCount: 3)))
        let shortEdge = WorkspacePeekPlacement(screen: shortScreen, workArea: shortScreen, notch: nil)
        precondition(shortScreen.contains(shortEdge.frame(expanded: true, chatCount: 3)))
        print("Workspace peek placement passed")
    }
}
