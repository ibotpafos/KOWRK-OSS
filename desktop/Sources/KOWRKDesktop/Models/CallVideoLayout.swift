struct CallVideoLayout {
    let pin: String?
    let featured: String?
    let previews: [String]

    init(cameras: [String], screens: [String], pin: String?) {
        let sources = screens + cameras
        let availablePin = pin.flatMap { sources.contains($0) ? $0 : nil }
        let featured = availablePin ?? screens.first
        self.pin = availablePin
        self.featured = featured
        previews = featured.map { id in sources.filter { $0 != id } } ?? []
    }
}
