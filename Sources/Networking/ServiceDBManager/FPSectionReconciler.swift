//
//  FPSectionReconciler.swift
//  ZenForms
//

import Foundation

/// Matches the sections of a form returned by the server with the sections on the phone.
///
/// The app changes a section's `sortPosition` when a scan or a section picker adds a section above it,
/// so the position does not identify a section: sections are matched by server id. A section added on
/// the phone has no server id until its first save, so it is matched by template and position instead.
enum FPSectionReconciler {
    /// Adding a section moves its scanner/picker down on the phone first ("01" -> "011"). The server ignores that
    /// and moves it only when the new section is saved, so until then the server still returns the old position.
    /// Keep the phone's position only in that case; otherwise the server's is the current one.
    static func position(local: String?, server: String?) -> String? {
        guard let local, let server, local.count > server.count, local.hasPrefix(server),
              local.dropFirst(server.count).allSatisfy({ $0 == "1" }) else { return server ?? local }
        return local
    }


    /// Pairs server sections with local ones. Each section is used at most once.
    /// A local section that has a server id is matched by that id only.
    static func pairs(server: [FPSectionDetails], local: [FPSectionDetails]) -> [(server: FPSectionDetails, local: FPSectionDetails)] {
        var result: [(server: FPSectionDetails, local: FPSectionDetails)] = []
        var freeServer = server
        var pending = local

        func match(_ isSame: (_ server: FPSectionDetails, _ local: FPSectionDetails) -> Bool) {
            pending.removeAll { section in
                guard let index = freeServer.firstIndex(where: { isSame($0, section) }) else { return false }
                result.append((server: freeServer.remove(at: index), local: section))
                return true
            }
        }

        match { $1.objectId != nil && $0.objectId == $1.objectId }

        // What is left without an id is new: only server sections no other local section owns are free.
        pending.removeAll { $0.objectId != nil }
        freeServer.removeAll { $0.isDeleted || !$0.isActive }
        newSectionKeys.forEach(match)
        return result
    }

    /// The server's copy of the local section that was just saved. `allLocal` must hold every section of
    /// the form, hidden ones too, so that a new section never takes a copy owned by another one.
    static func serverSection(for section: FPSectionDetails, in server: [FPSectionDetails], allLocal: [FPSectionDetails]) -> FPSectionDetails? {
        if let id = section.objectId { return server.first { $0.objectId == id } }

        // Other sections without an id are not saved yet, so they have no copy here and must not claim one.
        let ownedIds = Set(allLocal.compactMap { $0.objectId })
        let free = server.filter { copy in
            !copy.isDeleted && copy.isActive && !(copy.objectId.map(ownedIds.contains) ?? false)
        }
        for isSame in newSectionKeys {
            if let copy = free.first(where: { isSame($0, section) }) { return copy }
        }
        return nil
    }

    /// How a section without a server id is matched, most reliable first.
    private static let newSectionKeys: [(_ server: FPSectionDetails, _ local: FPSectionDetails) -> Bool] = [
        { isSameTemplate($0, $1) && isSamePosition($0, $1) && $0.displayName == $1.displayName },
        { isSameTemplate($0, $1) && isSamePosition($0, $1) },
        { isSameTemplate($0, $1) && $0.displayName == $1.displayName },
        { isSamePosition($0, $1) && $0.name == $1.name },
        { isSamePosition($0, $1) }
    ]

    private static func isSamePosition(_ lhs: FPSectionDetails, _ rhs: FPSectionDetails) -> Bool {
        lhs.sortPosition != nil && lhs.sortPosition == rhs.sortPosition
    }

    private static func isSameTemplate(_ lhs: FPSectionDetails, _ rhs: FPSectionDetails) -> Bool {
        guard let left = lhs.templateId, !left.isEmpty else { return false }
        return left == rhs.templateId
    }
}
