import Foundation

@main struct TestGlassPress {
    static func main() {
        let atCenter = GlassPressGeometry.transform(diameter: 54, displacement: .zero)
        precondition(abs(atCenter.m11 * 54 - 58) < 0.0001 && atCenter.m11 == atCenter.m22)
        let horizontal = GlassPressGeometry.transform(diameter: 54, displacement: CGSize(width: 30, height: 0))
        precondition(abs(horizontal.m41 - 2.4) < 0.0001 && horizontal.m42 == 0)
        precondition(horizontal.m11 > atCenter.m11 && horizontal.m22 < atCenter.m22)
        let vertical = GlassPressGeometry.transform(diameter: 54, displacement: CGSize(width: 0, height: 30))
        precondition(abs(vertical.m42 + 2.4) < 0.0001 && vertical.m41 == 0)
        precondition(abs(horizontal.m11 - vertical.m22) < 0.0001 && abs(horizontal.m22 - vertical.m11) < 0.0001)
        print("Glass press size, directional stretch and saturated travel passed")
    }
}
