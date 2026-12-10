import Foundation
import QuartzCore

enum GlassPressGeometry {
    static func transform(diameter: CGFloat, displacement: CGSize) -> CATransform3D {
        let distance = hypot(displacement.width, displacement.height)
        let lift = (diameter + 4) / diameter
        guard distance > 0 else { return CATransform3DMakeScale(lift, lift, 1) }

        let response = distance / (5 * diameter + distance)
        let axisBias = (abs(displacement.width) - abs(displacement.height)) / distance
        let stretch = 1 + 16 * response * abs(axisBias) / diameter
        let horizontalScale = axisBias >= 0 ? stretch : 1 / stretch
        var transform = CATransform3DMakeScale(lift * horizontalScale, lift / horizontalScale, 1)
        let travel = 24 * response / distance
        transform.m41 = displacement.width * travel
        transform.m42 = -displacement.height * travel
        return transform
    }
}
