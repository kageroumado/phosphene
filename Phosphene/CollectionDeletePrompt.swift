import SwiftUI

/// Confirms deleting a collection.
struct CollectionDeletePrompt: ViewModifier {
    @Environment(LibraryStore.self) private var store

    func body(content: Content) -> some View {
        content
            .alert(title, isPresented: Binding {
                store.deletingCollection != nil
            } set: {
                if !$0 {
                    store.deletingCollection = nil
                }
            }, presenting: store.deletingCollection) { collection in
                Button("Delete", role: .destructive) { store.deleteCollection(collection.id) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("The videos stay in your library.")
            }
    }

    private var title: String {
        store.deletingCollection.map { String(localized: "Delete the collection “\($0.name)”?") } ?? ""
    }
}
