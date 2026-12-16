import Foundation
import CoreData

/// Updates stable objects in one context transaction. The caller owns save/rollback.
enum LayoutStore {
    static func commit(groups: [LaunchpadGroup], hidden: [LaunchpadApp],
                       sources: [AppSourceItem]? = nil, to context: NSManagedObjectContext,
                       save: (() throws -> Void)? = nil) throws {
        do {
            try apply(groups: groups, hidden: hidden, sources: sources, to: context)
            if let save { try save() } else { try context.save() }
        } catch { context.rollback(); throw error }
    }

    static func apply(groups: [LaunchpadGroup], hidden: [LaunchpadApp],
                      sources: [AppSourceItem]? = nil, to context: NSManagedObjectContext) throws {
        let oldGroups = try context.fetch(NSFetchRequest<GroupEntity>(entityName: "GroupEntity"))
        let oldApps = try context.fetch(NSFetchRequest<AppEntity>(entityName: "AppEntity"))
        var groupsByID: [String: GroupEntity] = [:]
        var appsByID: [String: AppEntity] = [:]
        for entity in oldGroups {
            guard let id = entity.id, groupsByID[id] == nil else { context.delete(entity); continue }
            groupsByID[id] = entity
        }
        for entity in oldApps {
            guard let id = entity.id, appsByID[id] == nil else { context.delete(entity); continue }
            appsByID[id] = entity
        }
        func set(_ object: NSManagedObject, _ key: String, _ value: Any?) {
            let old = object.value(forKey: key) as? NSObject
            let new = value as? NSObject
            if old != new { object.setValue(value, forKey: key) }
        }
        func appEntity(_ app: LaunchpadApp, order: Int, hidden: Bool) -> AppEntity {
            let entity = appsByID.removeValue(forKey: app.id) ?? AppEntity(context: context)
            set(entity, "id", app.id); set(entity, "name", app.name)
            set(entity, "alias", app.alias); set(entity, "bundleId", app.bundleId)
            set(entity, "bundleName", app.bundleName); set(entity, "url", app.url)
            set(entity, "category", app.category); set(entity, "version", app.version)
            set(entity, "build", app.build); set(entity, "order", Int64(order))
            set(entity, "hidden", hidden)
            return entity
        }
        for group in groups {
            let entity = groupsByID.removeValue(forKey: group.id) ?? GroupEntity(context: context)
            set(entity, "id", group.id); set(entity, "name", group.name)
            set(entity, "page", Int64(group.page)); set(entity, "order", Int64(group.order))
            set(entity, "isFolder", group.isFolder)
            let children = group.apps.enumerated().map { index, app in
                appEntity(app, order: index, hidden: false)
            }
            let ordered = NSOrderedSet(array: children)
            if entity.apps != ordered { entity.apps = ordered }
        }
        for app in hidden {
            let entity = appEntity(app, order: app.order, hidden: true)
            if entity.group != nil { entity.group = nil }
        }
        // All surviving relationships are attached before obsolete objects are removed.
        appsByID.values.forEach(context.delete)
        groupsByID.values.forEach(context.delete)
        if let sources {
            let old = try context.fetch(NSFetchRequest<SourceEntity>(entityName: "SourceEntity"))
            var byID: [UUID: SourceEntity] = [:]
            for entity in old {
                guard let id = entity.id, byID[id] == nil else { context.delete(entity); continue }
                byID[id] = entity
            }
            for source in sources {
                let entity = byID.removeValue(forKey: source.id) ?? SourceEntity(context: context)
                set(entity, "id", source.id); set(entity, "path", source.path)
                set(entity, "enabled", source.enabled); set(entity, "type", Int64(source.type.rawValue))
            }
            byID.values.forEach(context.delete)
        }
    }
}
