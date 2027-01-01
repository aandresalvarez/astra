import SwiftUI

enum AstraMotion {
    static func disclosure(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .smooth(duration: 0.16, extraBounce: 0.0)
    }
}
