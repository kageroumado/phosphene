import SwiftUI
import UniformTypeIdentifiers

/// One library video dragged inside the library window, to drop on a collection in the
/// sidebar. A drag of several selected videos carries one item per video, so the system
/// draws the drag as a stack with a count, as in Finder.
nonisolated struct LibraryVideoItem: Codable, Identifiable, Transferable {
    static let contentType = UTType(exportedAs: "glass.kagerou.phosphene.library-video")

    let id: String

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: contentType)
    }
}

extension View {
    /// Make the grid's video tiles a drag container: dragging a selected tile drags the
    /// whole selection. Wallpaper Engine downloads are left alone.
    func libraryVideoDragContainer(selection: Set<String>, order: [String], enabled: Bool) -> some View {
        modifier(LibraryVideoDragContainer(selection: selection, order: order, enabled: enabled))
    }

    /// Clear the sidebar's drop target when a drag of library videos ends, wherever it
    /// was dropped or cancelled.
    func clearsCollectionDropTarget(_ store: LibraryStore) -> some View {
        onDragSessionUpdated { session in
            switch session.phase {
            case .ending, .ended: store.collectionDropTarget = nil
            default: break
            }
        }
    }

    /// One tile of a ``libraryVideoDragContainer(selection:order:enabled:)``.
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
    /// Add the videos dropped on this sidebar row to the collection `id`.
    func collectionDropTarget(_ id: String, store: LibraryStore) -> some View {
        modifier(CollectionDropTarget(id: id, store: store))
    }
}

/// While a drag is over the row it takes the list's selection look. The list draws that
/// look by itself only for a drag in the row's margins; over the row's content the drag
/// goes to SwiftUI, which reports it here and draws nothing. One target is kept for the
/// whole sidebar: a drag that moves from the content into the margins leaves without an
/// exit report, so the next row's entry, the drop or the end of the drag clears it.
private struct CollectionDropTarget: ViewModifier {
    let id: String
    let store: LibraryStore

    private var isTargeted: Bool {
        store.collectionDropTarget == id
    }

    func body(content: Content) -> some View {
        // One structure whether targeted or not: a branch would replace the drop target
        // in the middle of the drag.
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
