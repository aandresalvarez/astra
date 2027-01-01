import SwiftData
import SwiftUI
import ASTRAModels

extension Binding {
    /// A binding to a value that a model has.
    ///
    /// A control asks its binding by itself, also in the moment between the
    /// removal of the model and the page that goes away, and then nothing asks
    /// first whether the model is still there. Reading a removed model ends the
    /// app, so this gives what the page showed last.
    init(of model: some PersistentModel, get: @escaping () -> Value, set: @escaping (Value) -> Void) {
        let last = get()
        self.init(get: { model.isLive ? get() : last }, set: { if model.isLive { set($0) } })
    }
}
