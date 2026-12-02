import SwiftUI
import UniformTypeIdentifiers

/// A library video dragged onto a collection in the sidebar.
nonisolated struct LibraryVideoItem: Codable, Identifiable, Transferable {
    static let contentType = UTType(exportedAs: "glass.kagerou.phosphene.library-video")

    let id: String

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: contentType)
    }
}

extension View {
    /// Let a drag of a selected video tile carry the whole selection.
    func libraryVideoDragContainer(selection: Set<String>, order: [String], enabled: Bool) -> some View {
        modifier(LibraryVideoDragContainer(selection: selection, order: order, enabled: enabled))
    }

    /// Clear the sidebar's drop target when a drag ends.
    func clearsCollectionDropTarget(_ store: LibraryStore) -> some View {
        onDragSessionUpdated { session in
            switch session.phase {
            case .ending, .ended: store.collectionDropTarget = nil
            default: break
            }
        }
    }

    func libraryVideoDragItem(_ id: String, enabled: Bool) -> some View {
        modifier(LibraryVideoDragItem(id: id, enabled: enabled))
    }
}

private struct LibraryVideoDragContainer: ViewModifier {
    let selection: Set<String>
    let order: [String]
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled {
            content
                .dragContainer(for: LibraryVideoItem.self) { ids in ids.map(LibraryVideoItem.init(id:)) }
                .dragContainerSelection(order.filter(selection.contains))
        } else {
            content
        }
    }
}

private struct LibraryVideoDragItem: ViewModifier {
    let id: String
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled {
            content.draggable(containerItemID: id)
        } else {
            content
        }
    }
}

extension View {
    /// Add videos dropped on the row to the collection `id`.
    func collectionDropTarget(_ id: String, store: LibraryStore) -> some View {
        modifier(CollectionDropTarget(id: id, store: store))
    }
}

/// The list highlights a drop target only in a row's margins, so the row draws the same
/// look while a drag is over its content.
private struct CollectionDropTarget: ViewModifier {
    let id: String
    let store: LibraryStore

    private var isTargeted: Bool {
        store.collectionDropTarget == id
    }

    func body(content: Content) -> some View {
        // No branch on `isTargeted`: it would replace the drop target mid-drag.
        content
            .dropDestination(for: LibraryVideoItem.self) { items, _ in
                // SwiftUI reports no exit after a drop it accepted.
                store.collectionDropTarget = nil
                store.addVideos(Set(items.map(\.id)), toCollection: id)
                return true
            } isTargeted: { targeted in
                if targeted {
                    store.collectionDropTarget = id
                } else if isTargeted {
                    store.collectionDropTarget = nil
                }
            }
            .foregroundStyle(isTargeted ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
            .listRowBackground(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(.tint)
                    .padding(.horizontal, 10)
                    .opacity(isTargeted ? 1 : 0),
            )
    }
}
