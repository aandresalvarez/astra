import SwiftUI

extension ToolbarContent {
    /// macOS 26 draws a glass capsule behind every toolbar item. ASTRA's
    /// title and top-right controls already carry their own chrome, so the
    /// extra capsule reads as a second, darker boundary. Earlier macOS
    /// versions draw none, so there is nothing to hide there.
    @ToolbarContentBuilder
    func astraWithoutSharedBackground() -> some ToolbarContent {
        if #available(macOS 26.0, *) {
            sharedBackgroundVisibility(.hidden)
        } else {
            self
        }
    }
}
