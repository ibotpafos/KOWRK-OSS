@main struct TestCallVideoLayout {
    static func main() {
        let camera = "camera-a"
        let otherCamera = "camera-b"
        let screen = "screen-a"
        let otherScreen = "screen-b"

        let gallery = CallVideoLayout(cameras: [camera, otherCamera], screens: [], pin: nil)
        precondition(gallery.featured == nil && gallery.previews.isEmpty)

        let automatic = CallVideoLayout(cameras: [camera, otherCamera], screens: [screen], pin: nil)
        precondition(automatic.featured == screen && automatic.previews == [camera, otherCamera])

        let pinned = CallVideoLayout(cameras: [camera, otherCamera], screens: [screen], pin: camera)
        precondition(pinned.pin == camera && pinned.featured == camera)
        precondition(pinned.previews == [screen, otherCamera])

        let pinnedScreen = CallVideoLayout(cameras: [camera], screens: [screen, otherScreen], pin: otherScreen)
        precondition(pinnedScreen.featured == otherScreen && pinnedScreen.previews == [screen, camera])

        let cameraOff = CallVideoLayout(cameras: [otherCamera], screens: [screen], pin: camera)
        precondition(cameraOff.pin == nil && cameraOff.featured == screen)

        let presentationEnded = CallVideoLayout(cameras: [camera], screens: [], pin: screen)
        precondition(presentationEnded.pin == nil && presentationEnded.featured == nil)

        let audioOnly = CallVideoLayout(cameras: [], screens: [], pin: camera)
        precondition(audioOnly.pin == nil && audioOnly.featured == nil && audioOnly.previews.isEmpty)
        print("Call video gallery, screen priority, pinning and unavailable sources passed")
    }
}
