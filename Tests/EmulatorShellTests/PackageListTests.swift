import Testing
@testable import EmulatorShell

@Suite struct PackageListTests {
    @Test func readsBothFormats() {
        let spaced = """
        Installed packages:
          system-images/android-35/default/x86_64  9  Installed
        Available packages:
          system-images/android-36/google_apis/x86_64    7    Google APIs Intel x86_64 Atom System Image
          platforms/android-36    2    Android SDK Platform 36
        """
        let barred = """
        Installed packages:
          Path | Version | Description | Location
          system-images;android-35;default;x86_64 | 9 | Installed | system-images/android-35
        Available Packages:
          Path                                       | Version | Description
          -------                                    | ------- | -------
          system-images;android-36;google_apis;x86_64 | 7       | Google APIs Intel x86_64 Atom System Image
          platforms;android-36                       | 2       | Android SDK Platform 36
        """
        for output in [spaced, barred] {
            let images = SystemImage.parseAvailable(output)
            #expect(images.map(\.id) == ["system-images;android-36;google_apis;x86_64"])
            #expect(images.first?.revision == "7")
            #expect(images.first?.description == "Google APIs Intel x86_64 Atom System Image")
        }
    }

    /// A rounded screen in a mask with a bezel: it shows a little under the bezel's rim, not in the corners outside.
    @Test func findsTheScreenInAMask() {
        let size = 400
        /// How far inside a rounded square `inset` from the edges.
        func depth(_ x: Int, _ y: Int, inset: Double, radius: Double) -> Double {
            let across = min(Double(x), Double(size - 1 - x)) - inset, down = min(Double(y), Double(size - 1 - y)) - inset
            guard across < radius, down < radius else { return min(across, down) }
            return radius - ((radius - across) * (radius - across) + (radius - down) * (radius - down)).squareRoot()
        }
        var mask = RGBABuffer(width: size, height: size)
        for y in 0..<size {
            for x in 0..<size where depth(x, y, inset: 0, radius: 24) >= 0 && depth(x, y, inset: 10, radius: 14) < 0 { mask.bytes[(y * size + x) * 4 + 3] = 255 }
        }
        let opening = DeviceSkin.screenOpening(mask: mask)
        let shows = { (x: Int, y: Int) in opening[y * size + x] }
        #expect(shows(200, 200) && shows(10, 200) && shows(6, 200) && shows(200, 393))
        #expect(!shows(5, 200) && !shows(200, 394) && !shows(0, 200))
        #expect(!shows(0, 0) && !shows(399, 0) && !shows(0, 399) && !shows(399, 399))
    }
}
