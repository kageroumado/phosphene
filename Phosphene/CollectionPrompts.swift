import SwiftUI

/// The library window's prompts for collections: naming a new one, renaming one, and
/// confirming a deletion.
struct CollectionPrompts: ViewModifier {
    @Environment(LibraryStore.self) private var store
    @State private var name = ""

    func body(content: Content) -> some View {
        @Bindable var store = store
        content
            .alert("New Collection", isPresented: Binding(
                get: { store.newCollectionMembers != nil },
                set: {
                    if !$0 {
                        store.newCollectionMembers = nil
                    }
                },
            )) {
                TextField("Name", text: $name)
                Button("Create") { store.createCollection(named: name) }
                    .keyboardShortcut(.defaultAction)
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Each collection is its own group in System Settings › Wallpaper.")
            }
            .alert("Rename Collection", isPresented: isPresented($store.renamingCollection), presenting: store.renamingCollection) { collection in
                TextField("Name", text: $name)
                Button("Rename") { store.renameCollection(collection.id, to: name) }
                    .keyboardShortcut(.defaultAction)
                Button("Cancel", role: .cancel) {}
            }
            .alert(
                deleteTitle, isPresented: isPresented($store.deletingCollection), presenting: store.deletingCollection,
            ) { collection in
                Button("Delete", role: .destructive) { store.deleteCollection(collection.id) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("The videos stay in your library.")
            }
            .onChange(of: store.newCollectionMembers != nil) { _, isOpen in
                if isOpen {
                    name = ""
                }
            }
            .onChange(of: store.renamingCollection?.id) {
                name = store.renamingCollection?.name ?? ""
            }
    }

    private var deleteTitle: String {
        store.deletingCollection.map { String(localized: "Delete the collection “\($0.name)”?") } ?? ""
    }

    private func isPresented(_ item: Binding<VideoCollection?>) -> Binding<Bool> {
        Binding {
            item.wrappedValue != nil
        } set: {
            if !$0 {
                item.wrappedValue = nil
            }
        }
    }
}
